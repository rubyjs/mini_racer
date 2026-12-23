//! V8's process-wide setup, and a task queue per isolate.

use std::cell::RefCell;
use std::cmp::Reverse;
use std::collections::{BinaryHeap, HashMap, VecDeque};
use std::ffi::c_void;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering::SeqCst};
use std::sync::{Arc, Condvar, LazyLock, Mutex, MutexGuard, Once, RwLock, RwLockWriteGuard};
use std::time::{Duration, Instant};

struct Flags {
    pending: Vec<String>,
    sealed: bool,
}

static FLAGS: Mutex<Flags> = Mutex::new(Flags { pending: Vec::new(), sealed: false });
static QUEUES: LazyLock<Mutex<HashMap<usize, Arc<TaskQueue>>>> = LazyLock::new(Default::default);

/// Held for reading while a worker does something that a fork must not interrupt, and for
/// writing to wait for all of them. Isolate disposal also writes, see `dispose`.
static QUIESCE: RwLock<()> = RwLock::new(());
/// Lets one writer at a time wait for `QUIESCE`. Writers go first there, so many of them, such as
/// after a GC, would keep new contexts out.
static TURNSTILE: Mutex<()> = Mutex::new(());
static EXITING: AtomicBool = AtomicBool::new(false);
static SINGLE_THREADED: AtomicBool = AtomicBool::new(false);

/// Goes up in each forked child.
static GENERATION: AtomicU32 = AtomicU32::new(1);
/// The generation in which V8 started with its worker threads, or 0.
static THREADED_SINCE: AtomicU32 = AtomicU32::new(0);

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|e| e.into_inner())
}

/// Returns false if V8 has already started.
pub fn add_flag(flag: String) -> bool {
    let mut flags = lock(&FLAGS);
    if flags.sealed {
        return false;
    }
    match flag.replace(['-', '_'], "").as_str() {
        "singlethreaded" => SINGLE_THREADED.store(true, SeqCst),
        "nosinglethreaded" => SINGLE_THREADED.store(false, SeqCst),
        _ => {}
    }
    flags.pending.push(flag);
    true
}

pub fn single_threaded() -> bool {
    SINGLE_THREADED.load(SeqCst)
}

pub fn generation() -> u32 {
    GENERATION.load(SeqCst)
}

/// True in a forked child if V8's worker threads stayed behind in the parent.
pub fn inherited_without_threads() -> bool {
    let since = THREADED_SINCE.load(SeqCst);
    since != 0 && since != generation()
}

/// Must run on the thread that will use V8 or one of its ancestors, see `unprotected` below, and
/// inside `create`, because a fork in the middle would leave a V8 that never starts.
pub fn start() {
    static START: Once = Once::new();
    START.call_once(|| {
        let flags = {
            let mut flags = lock(&FLAGS);
            flags.sealed = true;
            std::mem::take(&mut flags.pending)
        };
        // V8 can drop the interrupt check from a loop it unrolls, and then nothing can stop it.
        v8::V8::set_flags_from_string("--no-turboshaft-loop-unrolling");
        // Isolates share the read-only heap. A snapshot that extends it would race with the others.
        v8::V8::set_flags_from_string("--no-extensible-ro-snapshot");
        // V8 can keep the heap pages of deleted isolates until another isolate collects garbage.
        v8::V8::set_flags_from_string("--no-memory-pool-share-memory-on-teardown");
        flags.iter().for_each(|flag| v8::V8::set_flags_from_string(flag));
        let single_threaded = single_threaded();
        if !single_threaded {
            THREADED_SINCE.store(generation(), SeqCst);
        }
        // Unprotected: with memory protection keys, threads that are older than V8 crash.
        let make = |threads| v8::new_custom_platform(threads, false, true, Foreground).make_shared();
        #[cfg(target_os = "linux")]
        let platform = if single_threaded { super::fork::without_threads(|| make(1)) } else { make(0) };
        #[cfg(not(target_os = "linux"))]
        let platform = make(if single_threaded { 1 } else { 0 });
        v8::V8::initialize_platform(platform);
        v8::V8::initialize();
    });
}

/// Runs work that a fork or process exit has to wait for. Skips it once the process is exiting.
pub fn housekeeping(work: impl FnOnce()) {
    let _guard = QUIESCE.read().unwrap_or_else(|e| e.into_inner());
    if !EXITING.load(SeqCst) {
        work();
    }
}

type Exclusive = (RwLockWriteGuard<'static, ()>, MutexGuard<'static, ()>);

fn exclusive() -> Exclusive {
    let turnstile = lock(&TURNSTILE);
    (QUIESCE.write().unwrap_or_else(|e| e.into_inner()), turnstile)
}

pub fn create<T>(work: impl FnOnce() -> T) -> T {
    let _guard = QUIESCE.read().unwrap_or_else(|e| e.into_inner());
    work()
}

/// Runs `drop_isolate` and forgets the isolate's queued tasks. No isolate may be created
/// meanwhile, because it could get the same address and lose its own tasks.
pub fn dispose(isolate: usize, drop_isolate: impl FnOnce()) {
    let _guard = exclusive();
    drop_isolate();
    let queue = lock(&QUEUES).remove(&isolate);
    drop(queue);
}

pub fn exiting() -> bool {
    EXITING.load(SeqCst)
}

/// C++ destructors run at process exit, so no worker may be inside V8 by then.
pub fn prepare_exit() {
    EXITING.store(true, SeqCst);
    drop(exclusive());
}

thread_local! {
    static FORK_GUARD: RefCell<Option<Exclusive>> = const { RefCell::new(None) };
}

pub fn before_fork() {
    let guard = exclusive();
    FORK_GUARD.with(|slot| *slot.borrow_mut() = Some(guard));
}

pub fn after_fork(in_child: bool) {
    if in_child {
        GENERATION.fetch_add(1, SeqCst);
    }
    FORK_GUARD.with(|slot| drop(slot.borrow_mut().take()));
}

/// Identifies an isolate the way V8 does when it calls the platform.
pub fn address(isolate: &mut v8::Isolate) -> usize {
    // SAFETY: `UnsafeRawIsolatePtr` is a transparent wrapper around a pointer.
    unsafe { std::mem::transmute::<v8::UnsafeRawIsolatePtr, usize>(isolate.as_raw_isolate_ptr()) }
}

pub fn queue_for(isolate: usize) -> Arc<TaskQueue> {
    lock(&QUEUES).entry(isolate).or_default().clone()
}

struct Delayed {
    due: Instant,
    order: u64,
    task: v8::Task,
}

impl PartialEq for Delayed {
    fn eq(&self, other: &Self) -> bool {
        (self.due, self.order) == (other.due, other.order)
    }
}
impl Eq for Delayed {}
impl PartialOrd for Delayed {
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}
impl Ord for Delayed {
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        (self.due, self.order).cmp(&(other.due, other.order))
    }
}

#[derive(Default)]
struct Tasks {
    ready: VecDeque<v8::Task>,
    delayed: BinaryHeap<Reverse<Delayed>>,
    order: u64,
}

impl Tasks {
    fn pop(&mut self) -> Option<v8::Task> {
        while self.delayed.peek().is_some_and(|d| d.0.due <= Instant::now()) {
            let due = self.delayed.pop()?.0;
            self.ready.push_back(due.task);
        }
        self.ready.pop_front()
    }
}

#[derive(Default)]
pub struct TaskQueue {
    tasks: Mutex<Tasks>,
    changed: Condvar,
}

impl TaskQueue {
    fn push(&self, task: v8::Task, delay: f64) {
        let mut tasks = lock(&self.tasks);
        let delay = Duration::try_from_secs_f64(delay).unwrap_or(Duration::from_secs(86_400 * 365));
        if delay.is_zero() {
            tasks.ready.push_back(task);
        } else {
            tasks.order += 1;
            let order = tasks.order;
            tasks.delayed.push(Reverse(Delayed { due: Instant::now() + delay, order, task }));
        }
        self.changed.notify_all();
    }

    pub fn pop(&self) -> Option<v8::Task> {
        lock(&self.tasks).pop()
    }

    /// Waits for a task. Returns `None` once `stop` is true.
    pub fn wait(&self, stop: impl Fn() -> bool) -> Option<v8::Task> {
        let mut tasks = lock(&self.tasks);
        loop {
            if stop() {
                return None;
            }
            if let Some(task) = tasks.pop() {
                return Some(task);
            }
            let next = tasks.delayed.peek().map(|d| d.0.due);
            tasks = match next {
                None => self.changed.wait(tasks).unwrap_or_else(|e| e.into_inner()),
                Some(due) => {
                    let delay = due.saturating_duration_since(Instant::now());
                    self.changed.wait_timeout(tasks, delay).unwrap_or_else(|e| e.into_inner()).0
                }
            };
        }
    }

    pub fn wake(&self) {
        let _tasks = lock(&self.tasks);
        self.changed.notify_all();
    }
}

struct Foreground;

impl v8::PlatformImpl for Foreground {
    fn post_task(&self, isolate: *mut c_void, task: v8::Task) {
        queue_for(isolate as usize).push(task, 0.0);
    }

    fn post_non_nestable_task(&self, isolate: *mut c_void, task: v8::Task) {
        queue_for(isolate as usize).push(task, 0.0);
    }

    fn post_delayed_task(&self, isolate: *mut c_void, task: v8::Task, delay: f64) {
        queue_for(isolate as usize).push(task, delay);
    }

    fn post_non_nestable_delayed_task(&self, isolate: *mut c_void, task: v8::Task, delay: f64) {
        queue_for(isolate as usize).push(task, delay);
    }

    fn post_idle_task(&self, _isolate: *mut c_void, _task: v8::IdleTask) {}
}
