//! Stopping JavaScript from other threads.

use std::sync::atomic::{AtomicU32, Ordering::SeqCst};
use std::sync::{Arc, OnceLock};

use super::platform::TaskQueue;

/// Reasons are separate bits, so that withdrawing one leaves the others in force.
#[derive(Clone, Copy)]
#[repr(u32)]
pub enum Reason {
    Stop = 1,
    Deadline = 2,
    Memory = 4,
    /// Ruby is unwinding past the JavaScript.
    Unwind = 8,
}

#[derive(Default)]
pub struct Control {
    reasons: AtomicU32,
    isolate: OnceLock<v8::IsolateHandle>,
    tasks: OnceLock<Arc<TaskQueue>>,
}

pub struct Reasons(u32);

impl Reasons {
    pub fn any(&self) -> bool {
        self.0 != 0
    }

    pub fn has(&self, reason: Reason) -> bool {
        self.0 & reason as u32 != 0
    }
}

impl Control {
    pub fn connect(&self, isolate: v8::IsolateHandle, tasks: Arc<TaskQueue>) {
        let _ = self.isolate.set(isolate);
        let _ = self.tasks.set(tasks);
    }

    pub fn terminate(&self, reason: Reason) {
        self.reasons.fetch_or(reason as u32, SeqCst);
        if let Some(isolate) = self.isolate.get() {
            isolate.terminate_execution();
        }
        if let Some(tasks) = self.tasks.get() {
            tasks.wake();
        }
    }

    pub fn withdraw(&self, reason: Reason) {
        let before = self.reasons.fetch_and(!(reason as u32), SeqCst);
        if before != reason as u32 {
            return;
        }
        let Some(isolate) = self.isolate.get() else { return };
        isolate.cancel_terminate_execution();
        // Another thread may have asked for a stop just before the cancel.
        if self.pending().any() {
            isolate.terminate_execution();
        }
    }

    /// Forgets all requests to stop.
    pub fn clear(&self) {
        self.take();
        if let Some(isolate) = self.isolate.get() {
            isolate.cancel_terminate_execution();
        }
    }

    pub fn pending(&self) -> Reasons {
        Reasons(self.reasons.load(SeqCst))
    }

    pub fn take(&self) -> Reasons {
        Reasons(self.reasons.swap(0, SeqCst))
    }
}
