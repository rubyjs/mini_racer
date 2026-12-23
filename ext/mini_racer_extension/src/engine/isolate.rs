//! One V8 isolate with its context.

use std::cell::{Cell, RefCell};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::rc::Rc;
use std::sync::Arc;

use super::control::{Control, Reason};
use super::link::{Link, Ticket};
use super::memory::Memory;
use super::message::{Failure, Kind, Payload, Reply, Request};
use super::platform::{self, TaskQueue};
use super::rejections::Rejections;
use super::{buffers, callback, script, snapshot};

#[derive(Default, Clone)]
pub struct Options {
    pub max_memory: usize,
    pub snapshot: Vec<u8>,
    pub raise_on_unhandled_rejection: bool,
    pub capture_error_values: bool,
}

/// What callbacks need to know. Lives in the isolate, so only the thread holding its lock uses it.
pub struct Host {
    pub control: Arc<Control>,
    pub memory: Arc<Memory>,
    pub strip: v8::Global<v8::Function>,
    pub exception_key: v8::Global<v8::Private>,
    pub ticket: Cell<Ticket>,
    /// The last Ruby exception that JavaScript got, and the last one that Ruby has forgotten.
    pub last_exception: Cell<u32>,
    pub forgotten_exception: Cell<u32>,
    rejections: Rejections,
    link: RefCell<Arc<Link>>,
    tasks: Arc<TaskQueue>,
    evaluations: Cell<u32>,
    attachments: Cell<u32>,
    /// No script has run in this one.
    pub safe_context: v8::Global<v8::Context>,
    pub capture_error_values: bool,
}

pub struct Frame<'h> {
    pub nested: bool,
    host: &'h Host,
}

impl Drop for Frame<'_> {
    fn drop(&mut self) {
        self.host.evaluations.set(self.host.evaluations.get() - 1);
        if !self.nested {
            self.host.memory.evaluation(false);
        }
        self.host.end_turn();
    }
}

impl Host {
    pub fn link(&self) -> Arc<Link> {
        self.link.borrow().clone()
    }

    pub fn enter(&self) -> Frame<'_> {
        let depth = self.evaluations.replace(self.evaluations.get() + 1);
        if depth == 0 {
            self.memory.evaluation(true);
        }
        Frame { nested: depth > 0, host: self }
    }

    /// Ruby drops its exceptions once the outermost request is done.
    fn end_turn(&self) {
        if self.evaluations.get() + self.attachments.get() == 0 {
            self.rejections.clear();
            self.forgotten_exception.set(self.last_exception.get());
        }
    }

    /// Throws the reason of a rejection that nothing handled. A nested request leaves that to the
    /// outermost one, because the JavaScript in between can still add a handler.
    pub fn throw_unhandled_rejection(&self, scope: &mut v8::PinScope<'_, '_>) -> bool {
        let outermost = self.evaluations.get() + self.attachments.get() == 1;
        if !outermost || self.rejections.is_empty() || self.stopping(scope) {
            return false;
        }
        let reason = self.rejections.take_first(scope);
        reason.map(|reason| scope.throw_exception(reason)).is_some()
    }

    pub fn attaching(&self) -> bool {
        self.attachments.get() > 0
    }

    pub fn stopping(&self, scope: &v8::Isolate) -> bool {
        self.control.pending().any() || scope.is_execution_terminating()
    }

    /// If JavaScript was stopped, makes the isolate usable again and says why it stopped. For a
    /// nested evaluation the reason stays pending, because the outer one has to stop too.
    pub fn absorb_stop(&self, scope: &mut v8::PinScope<'_, '_>, nested: bool) -> Option<Kind> {
        let reasons = if nested { self.control.pending() } else { self.control.take() };
        if !reasons.any() && !scope.is_execution_terminating() {
            return None;
        }
        scope.cancel_terminate_execution();
        if !nested && !self.attaching() {
            // Promise jobs that are still queued must not run later without a time limit. V8
            // drops them if it is stopped while it runs them.
            v8::tc_scope!(let scope, scope);
            scope.terminate_execution();
            scope.perform_microtask_checkpoint();
            scope.cancel_terminate_execution();
        }
        Some(if reasons.has(Reason::Memory) { Kind::OutOfMemory } else { Kind::Terminated })
    }

    /// Runs promise jobs after an outermost evaluation, but not if it was stopped: they would
    /// replace the exception that explains why.
    pub fn with_checkpoint<'s, 'i, T>(
        &self,
        scope: &mut v8::PinScope<'s, 'i>,
        run: impl FnOnce(&mut v8::PinScope<'s, 'i>) -> T,
    ) -> T {
        if self.evaluations.get() > 1 || self.attaching() {
            return run(scope);
        }
        let policy = scope.get_microtasks_policy();
        scope.set_microtasks_policy(v8::MicrotasksPolicy::Explicit);
        let result = run(scope);
        scope.set_microtasks_policy(policy);
        if !self.stopping(scope) {
            scope.perform_microtask_checkpoint();
        }
        result
    }

    /// Waits for a promise. `None` means that it was rejected or that JavaScript was stopped.
    pub fn settle<'s>(
        &self,
        scope: &mut v8::PinScope<'s, '_>,
        value: v8::Local<'s, v8::Value>,
    ) -> Option<v8::Local<'s, v8::Value>> {
        let Ok(promise) = v8::Local::<v8::Promise>::try_from(value) else { return Some(value) };
        loop {
            if !self.stopping(scope) {
                scope.perform_microtask_checkpoint();
            }
            match promise.state() {
                v8::PromiseState::Fulfilled => return Some(promise.result(scope)),
                v8::PromiseState::Rejected => {
                    scope.throw_exception(promise.result(scope));
                    return None;
                }
                v8::PromiseState::Pending => {}
            }
            if self.memory.exceeded(scope, false) {
                self.control.terminate(Reason::Memory);
            }
            if self.stopping(scope) || self.throw_unhandled_rejection(scope) {
                return None;
            }
            v8::scope!(let _scope, scope);
            self.tasks.wait(|| self.control.pending().any())?.run();
        }
    }

    fn pump(&self, scope: &mut v8::PinScope<'_, '_>) -> Reply {
        let frame = self.enter();
        v8::tc_scope!(let scope, scope);
        let Some(task) = self.tasks.pop() else { return Ok(Payload::Bool(false)) };
        task.run();
        if !self.stopping(scope) && !scope.has_caught() {
            scope.perform_microtask_checkpoint();
            if self.throw_unhandled_rejection(scope) {
                return script::fail(self, scope);
            }
        }
        if !frame.nested {
            self.absorb_stop(scope, false);
        }
        Ok(Payload::Bool(true))
    }

    fn attach(&self, scope: &mut v8::PinScope<'_, '_>, path: &super::message::Text, id: u32) -> Reply {
        self.attachments.set(self.attachments.get() + 1);
        let attached = {
            v8::tc_scope!(let scope, scope);
            let attached =
                callback::attach(scope, path, id).filter(|()| !self.throw_unhandled_rejection(scope));
            attached.ok_or_else(|| {
                match scope.exception().and_then(|e| callback::ruby_exception(self, scope, e)) {
                    Some(id) => Failure::Ruby(id),
                    None => script::describe_attach(self, scope),
                }
            })
        };
        self.attachments.set(self.attachments.get() - 1);
        self.end_turn();
        attached.map(|()| Payload::Nothing)
    }

    pub fn dispatch(&self, scope: &mut v8::PinScope<'_, '_>, ticket: Ticket, request: Request) -> Reply {
        v8::scope!(let scope, scope);
        let outer = self.ticket.replace(ticket);
        let reply = match request {
            Request::Eval { source, filename, wait, module } => {
                script::eval(self, scope, &source, &filename, wait, module)
            }
            Request::Call { path, arguments, wait } => script::call(self, scope, &path, &arguments, wait),
            Request::Attach { path, callback } => self.attach(scope, &path, callback),
            Request::HeapStats => Ok(Payload::Stats(heap_stats(scope))),
            Request::HeapSnapshot => {
                let mut bytes = Vec::new();
                scope.take_heap_snapshot(|chunk| {
                    bytes.extend_from_slice(chunk);
                    true
                });
                Ok(Payload::Bytes(bytes))
            }
            Request::MicrotaskCheckpoint => {
                let _frame = self.enter();
                v8::tc_scope!(let scope, scope);
                scope.perform_microtask_checkpoint();
                if self.throw_unhandled_rejection(scope) {
                    script::fail(self, scope)
                } else {
                    Ok(Payload::Nothing)
                }
            }
            Request::PumpMessageLoop => self.pump(scope),
            Request::LowMemory => {
                scope.low_memory_notification();
                Ok(Payload::Nothing)
            }
        };
        self.ticket.set(outer);
        reply
    }
}

fn heap_stats(isolate: &mut v8::Isolate) -> Vec<(&'static str, usize)> {
    let stats = isolate.get_heap_statistics();
    vec![
        ("total_heap_size", stats.total_heap_size()),
        ("total_heap_size_executable", stats.total_heap_size_executable()),
        ("total_physical_size", stats.total_physical_size()),
        ("total_available_size", stats.total_available_size()),
        ("total_global_handles_size", stats.total_global_handles_size()),
        ("used_global_handles_size", stats.used_global_handles_size()),
        ("used_heap_size", stats.used_heap_size()),
        ("heap_size_limit", stats.heap_size_limit()),
        ("malloced_memory", stats.malloced_memory()),
        ("external_memory", stats.external_memory()),
        ("peak_malloced_memory", stats.peak_malloced_memory()),
        ("number_of_native_contexts", stats.number_of_native_contexts()),
        ("number_of_detached_contexts", stats.number_of_detached_contexts()),
    ]
}

pub struct Isolate {
    context: v8::Global<v8::Context>,
    memory: Arc<Memory>,
    shared: Option<v8::SharedIsolate>,
    address: usize,
}

impl Isolate {
    pub fn new(options: Options, control: Arc<Control>, link: Arc<Link>) -> Result<Self, String> {
        platform::start();
        let memory = Memory::new(options.max_memory, options.snapshot.len(), control.clone());
        let mut params = v8::CreateParams::default();
        if memory.limited() {
            params = params.array_buffer_allocator(buffers::allocator(memory.clone()).make_shared());
        }
        if !options.snapshot.is_empty() {
            params = params.snapshot_blob(options.snapshot.into());
        }
        let mut isolate = v8::Isolate::new(params);
        let address = platform::address(&mut isolate);
        let tasks = platform::queue_for(address);
        let context = {
            v8::scope!(let scope, &mut isolate);
            let (safe_context, strip) = {
                let context = snapshot::safe_context(scope);
                let scope = &mut v8::ContextScope::new(scope, context);
                let strip = compile_strip(scope).ok_or("failed to set up the context")?;
                (v8::Global::new(scope, context), v8::Global::new(scope, strip))
            };
            let (context, _) = snapshot::new_context(scope);
            let key = v8::Private::new(scope, None);
            let host = Host {
                control: control.clone(),
                memory: memory.clone(),
                strip,
                exception_key: v8::Global::new(scope, key),
                ticket: Cell::new(0),
                last_exception: Cell::new(0),
                forgotten_exception: Cell::new(0),
                rejections: Rejections::default(),
                link: RefCell::new(link),
                tasks: tasks.clone(),
                evaluations: Cell::new(0),
                attachments: Cell::new(0),
                safe_context,
                capture_error_values: options.capture_error_values,
            };
            let context = v8::Global::new(scope, context);
            scope.set_slot(Rc::new(host));
            if options.raise_on_unhandled_rejection {
                scope.set_promise_reject_callback(on_rejection);
            }
            context
        };
        memory.enforce(&mut isolate);
        control.connect(isolate.thread_safe_handle(), tasks);
        // SAFETY: no reference from `Global::open` is alive, and no handles were sent elsewhere.
        let shared = unsafe { isolate.try_into_shared() }.map_err(|e| e.kind().to_string())?;
        Ok(Isolate { context, memory, shared: Some(shared), address })
    }

    fn enter<T>(
        &self,
        link: &Arc<Link>,
        run: impl FnOnce(&Host, &mut v8::PinScope<'_, '_>) -> T,
    ) -> Option<T> {
        let mut isolate = self.shared.as_ref()?.lock();
        let host = isolate.get_slot::<Rc<Host>>()?.clone();
        host.link.replace(link.clone());
        // V8 keeps a stop request for the thread that had the lock, so it can be lost or stale here.
        if host.control.pending().any() {
            isolate.terminate_execution();
        } else {
            isolate.cancel_terminate_execution();
        }
        v8::scope_with_context!(let scope, &mut *isolate, &self.context);
        Some(run(&host, scope))
    }

    pub fn run(&self, link: &Arc<Link>, ticket: Ticket, request: Request) -> Reply {
        self.enter(link, |host, scope| host.dispatch(scope, ticket, request))
            .unwrap_or_else(|| Err(Failure::internal("no isolate")))
    }

    pub fn collect_garbage(&self, link: &Arc<Link>) {
        self.enter(link, |_, scope| scope.low_memory_notification());
    }
}

impl Drop for Isolate {
    fn drop(&mut self) {
        self.memory.stop_enforcing();
        let shared = self.shared.take();
        platform::dispose(self.address, || drop(shared));
    }
}

unsafe extern "C" fn on_rejection(message: v8::PromiseRejectMessage) {
    // SAFETY: V8 calls this on the thread that runs the isolate, inside one of its contexts.
    v8::callback_scope!(unsafe scope, &message);
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if let Some(host) = scope.get_slot::<Rc<Host>>().cloned() {
            host.rejections.note(scope, &message);
        }
    }));
}

fn compile_strip<'s>(scope: &mut v8::PinScope<'s, '_>) -> Option<v8::Local<'s, v8::Function>> {
    let source = v8::String::new(scope, include_str!("../js/strip.js"))?;
    v8::Script::compile(scope, source, None)?.run(scope)?.try_into().ok()
}
