//! The `max_memory` limit: V8's heap plus the memory outside it, such as ArrayBuffers and wasm.

use std::ffi::c_void;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering::SeqCst};

use super::control::{Control, Reason};

/// V8 aborts if a small typed array cannot get its buffer, so small requests always succeed.
const ALWAYS_ALLOWED: usize = 256;

pub struct Memory {
    limit: usize,
    max_buffer: usize,
    control: Arc<Control>,
    enforcing: AtomicBool,
    allocated: AtomicUsize,
    allocations: AtomicU64,
    collections: AtomicU64,
    /// Which collection had finished when an allocation was last refused. 0 if none was.
    refused_after: AtomicU64,
    /// An allocation was refused before and after a collection.
    exhausted: AtomicBool,
    running: AtomicBool,
    checking: AtomicBool,
    /// Identifies the current evaluation, so that an interrupt left over from another does nothing.
    evaluation: AtomicU64,
    queued_for: AtomicU64,
    seen_allocations: AtomicU64,
    seen_external: AtomicU64,
}

struct Usage {
    heap: u64,
    registered: u64,
    external: u64,
}

impl Memory {
    pub fn new(limit: usize, snapshot_size: usize, control: Arc<Control>) -> Arc<Self> {
        Arc::new(Memory {
            limit,
            max_buffer: limit.max(snapshot_size),
            control,
            enforcing: AtomicBool::new(false),
            allocated: AtomicUsize::new(0),
            allocations: AtomicU64::new(0),
            collections: AtomicU64::new(1),
            refused_after: AtomicU64::new(0),
            exhausted: AtomicBool::new(false),
            running: AtomicBool::new(false),
            checking: AtomicBool::new(false),
            evaluation: AtomicU64::new(1),
            queued_for: AtomicU64::new(0),
            seen_allocations: AtomicU64::new(0),
            seen_external: AtomicU64::new(0),
        })
    }

    pub fn limited(&self) -> bool {
        self.limit > 0
    }

    /// Setting up a context from a large snapshot must not fail, so the limit applies after it.
    pub fn enforce(self: &Arc<Self>, isolate: &mut v8::Isolate) {
        if self.limited() {
            let data = Arc::as_ptr(self) as *mut c_void;
            isolate.add_gc_epilogue_callback(after_collection, data, v8::GCType::kGCTypeAll);
            self.enforcing.store(true, SeqCst);
        }
    }

    pub fn stop_enforcing(&self) {
        self.enforcing.store(false, SeqCst);
    }

    /// Marks the start and end of an outermost evaluation.
    pub fn evaluation(&self, running: bool) {
        if self.limited() {
            self.evaluation.fetch_add(1, SeqCst);
            self.running.store(running, SeqCst);
            self.exhausted.store(false, SeqCst);
            self.refused_after.store(0, SeqCst);
        }
    }

    pub fn take_exhausted(&self) -> bool {
        let exhausted = self.exhausted.swap(false, SeqCst);
        if exhausted {
            self.refused_after.store(0, SeqCst);
        }
        exhausted
    }

    fn measure(&self, isolate: &mut v8::Isolate) -> Usage {
        let stats = isolate.get_heap_statistics();
        let registered = isolate.adjust_amount_of_external_allocated_memory(0).max(0) as u64;
        let buffers = stats.external_memory() as u64;
        let allocated = self.allocated.load(SeqCst) as u64;
        // V8's count and ours overlap for ArrayBuffers only. Wasm memory is just in V8's.
        let external = registered.saturating_sub(buffers) + allocated.max(buffers);
        Usage { heap: stats.used_heap_size() as u64, registered, external }
    }

    fn exceeded_by(&self, usage: &Usage) -> bool {
        usage.heap + usage.external > self.limit as u64
    }

    fn remember(&self, usage: &Usage, allocations: u64) {
        self.seen_allocations.store(allocations, SeqCst);
        self.seen_external.store(usage.registered, SeqCst);
    }

    /// Collects garbage before it says yes. With `only_if_grown`, skips that when just the heap
    /// is over the limit, because a collection has already looked at it.
    pub fn exceeded(&self, isolate: &mut v8::Isolate, only_if_grown: bool) -> bool {
        if !self.limited() || self.control.pending().any() || isolate.is_execution_terminating() {
            return false;
        }
        if self.take_exhausted() {
            return true;
        }
        let usage = self.measure(isolate);
        let allocations = self.allocations.load(SeqCst);
        if !self.exceeded_by(&usage) {
            self.remember(&usage, allocations);
            return false;
        }
        if usage.external == 0 {
            return false;
        }
        let grown = allocations != self.seen_allocations.load(SeqCst)
            || usage.registered > self.seen_external.load(SeqCst);
        if only_if_grown && usage.heap > self.limit as u64 && !grown {
            return false;
        }
        self.evaluation.fetch_add(1, SeqCst);
        self.checking.store(true, SeqCst);
        isolate.low_memory_notification();
        self.checking.store(false, SeqCst);
        let usage = self.measure(isolate);
        if self.exceeded_by(&usage) {
            return true;
        }
        self.remember(&usage, self.allocations.load(SeqCst));
        false
    }

    fn collected(&self, isolate: &mut v8::Isolate) {
        self.collections.fetch_add(1, SeqCst);
        if self.checking.load(SeqCst) {
            return;
        }
        let usage = self.measure(isolate);
        self.seen_external.fetch_min(usage.registered, SeqCst);
        if usage.heap > self.limit as u64 {
            self.control.terminate(Reason::Memory);
            return;
        }
        let suspicious = self.exhausted.load(SeqCst) || (usage.external > 0 && self.exceeded_by(&usage));
        if self.running.load(SeqCst) && suspicious {
            // V8 does not allow a collection inside a collection, so look closer at an interrupt.
            let evaluation = self.evaluation.load(SeqCst);
            if self.queued_for.swap(evaluation, SeqCst) == 0 {
                let data = self as *const Self as *mut c_void;
                isolate.thread_safe_handle().request_interrupt(look_closer, data);
            }
        }
    }

    /// Counts a buffer. False if the limit does not allow it.
    pub fn take_buffer(&self, size: usize) -> bool {
        if self.enforcing.load(SeqCst) && size > ALWAYS_ALLOWED {
            if size > self.limit {
                return false;
            }
            let reserved = self.allocated.try_update(SeqCst, SeqCst, |allocated| {
                allocated.checked_add(size).filter(|total| *total <= self.limit)
            });
            if reserved.is_err() {
                // V8 collects garbage after a refusal and then asks again.
                let now = self.collections.load(SeqCst);
                let before = self.refused_after.swap(now, SeqCst);
                if before != 0 && before != now {
                    self.exhausted.store(true, SeqCst);
                }
                return false;
            }
            if self.refused_after.swap(0, SeqCst) != 0 {
                self.exhausted.store(false, SeqCst);
            }
        } else {
            self.allocated.fetch_add(size, SeqCst);
        }
        self.allocations.fetch_add(1, SeqCst);
        true
    }

    pub fn give_back_buffer(&self, size: usize) {
        self.allocated.fetch_sub(size, SeqCst);
    }

    pub fn max_buffer(&self) -> usize {
        self.max_buffer.min(v8::ArrayBuffer::MAX_BYTE_LENGTH)
    }
}

unsafe extern "C" fn after_collection(
    isolate: v8::UnsafeRawIsolatePtr,
    _type: v8::GCType,
    _flags: v8::GCCallbackFlags,
    data: *mut c_void,
) {
    // SAFETY: V8 passes its live isolate, and the isolate's allocator keeps the `Memory` alive.
    let (mut isolate, memory) =
        unsafe { (v8::Isolate::from_raw_isolate_ptr(isolate), &*(data as *const Memory)) };
    memory.collected(&mut isolate);
}

unsafe extern "C" fn look_closer(isolate: v8::UnsafeRawIsolatePtr, data: *mut c_void) {
    // SAFETY: as in `after_collection`.
    let (mut isolate, memory) =
        unsafe { (v8::Isolate::from_raw_isolate_ptr(isolate), &*(data as *const Memory)) };
    let queued_for = memory.queued_for.swap(0, SeqCst);
    if queued_for == memory.evaluation.load(SeqCst) && memory.exceeded(&mut isolate, false) {
        memory.control.terminate(Reason::Memory);
    }
}
