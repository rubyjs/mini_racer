//! Finds rejected promises that nothing handles.

use std::cell::RefCell;

type Promise = v8::Global<v8::Promise>;

/// Promises that were rejected without a handler in the current turn, oldest first.
#[derive(Default)]
pub struct Rejections(RefCell<Vec<Promise>>);

impl Rejections {
    pub fn note(&self, scope: &v8::PinScope<'_, '_>, message: &v8::PromiseRejectMessage) {
        let promise = message.get_promise();
        let mut pending = self.0.borrow_mut();
        match message.get_event() {
            v8::PromiseRejectEvent::PromiseRejectWithNoHandler => {
                pending.push(v8::Global::new(scope, promise));
            }
            // Keeps `Promise.reject().catch()` in a loop from filling the list. `take_first` drops the rest.
            v8::PromiseRejectEvent::PromiseHandlerAddedAfterReject => {
                pending.pop_if(|last| *last == promise);
            }
            _ => {}
        }
    }

    pub fn is_empty(&self) -> bool {
        self.0.borrow().is_empty()
    }

    pub fn clear(&self) {
        self.0.take();
    }

    /// The reason of the first promise that still has no handler. Forgets them all.
    pub fn take_first<'s>(&self, scope: &v8::PinScope<'s, '_>) -> Option<v8::Local<'s, v8::Value>> {
        let pending = self.0.take();
        let mut promises = pending.iter().map(|promise| v8::Local::new(scope, promise));
        promises.find(|promise| !promise.has_handler()).map(|promise| promise.result(scope))
    }
}
