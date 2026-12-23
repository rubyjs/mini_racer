//! `Context`: runs requests on the context's worker and Ruby callbacks on the calling thread.

use std::cell::{Cell, RefCell};
use std::sync::Arc;
use std::time::{Duration, Instant};

use magnus::error::ErrorType;
use magnus::rb_sys::AsRawValue;
use magnus::scan_args::scan_args;
use magnus::typed_data::Obj;
use magnus::value::{Opaque, ReprValue};
use magnus::{
    Class, DataTypeFunctions, Error, Exception, Integer, IntoValue, Module, RArray, RClass, RHash, RModule,
    RString, Ruby, Thread, TryConvert, TypedData, Value, gc,
};

use crate::classes::Classes;
use crate::convert::{self, DumpError};
use crate::engine::control::Reason;
use crate::engine::link::{Enter, Link, Ticket};
use crate::engine::message::{CallbackError, Data, Event, Failure, Kind, Payload, Reply, Request, Text};
use crate::engine::{self, Engine, Options, platform};
use crate::gate::Operation;
use crate::rb;
use crate::snapshot::Snapshot;

#[derive(TypedData, Default)]
#[magnus(class = "MiniRacer::Context", mark, size, free_immediately)]
pub struct Context {
    state: RefCell<State>,
    procs: Cell<Option<Opaque<RArray>>>,
    /// Ruby exceptions that passed through JavaScript, by the number that JavaScript knows.
    exceptions: Cell<Option<Opaque<RHash>>>,
    last_exception: Cell<u32>,
    /// The thread that has the context. Marked so that no other thread gets its address.
    owner: Cell<Option<Opaque<Thread>>>,
    /// A `SourceMaps` if the context was made with `source_maps: true`.
    source_maps: Cell<Option<Opaque<Value>>>,
    timeout: Cell<Option<Duration>>,
    deadline: Cell<Option<Instant>>,
    pumping: Cell<bool>,
}

#[derive(Default)]
enum State {
    #[default]
    New,
    Ready(Worker),
    Disposed,
}

struct Worker {
    engine: Arc<Engine>,
    link: Arc<Link>,
    idle_gc: Option<Duration>,
    generation: u32,
}

impl Drop for Worker {
    fn drop(&mut self) {
        if self.generation != platform::generation() || platform::exiting() {
            // The isolate is unusable, or V8 may be shutting down.
            std::mem::forget(self.engine.clone());
        } else {
            self.link.close();
        }
    }
}

impl DataTypeFunctions for Context {
    fn mark(&self, marker: &gc::Marker) {
        if let Some(procs) = self.procs.get() {
            marker.mark(procs);
        }
        if let Some(exceptions) = self.exceptions.get() {
            marker.mark(exceptions);
        }
        if let Some(source_maps) = self.source_maps.get() {
            marker.mark(source_maps);
        }
        if let Some(owner) = self.owner.get() {
            marker.mark(owner);
        }
    }

    fn size(&self) -> usize {
        size_of::<Self>()
    }
}

/// Undoes `Link::enter`.
struct Turn<'a> {
    context: &'a Context,
    link: Arc<Link>,
    outermost: bool,
    generation: u32,
}

impl Turn<'_> {
    /// True in a child that was forked during this turn. The worker is still in the parent.
    fn is_inherited(&self) -> bool {
        self.generation != platform::generation()
    }
}

impl Drop for Turn<'_> {
    fn drop(&mut self) {
        if self.outermost {
            self.context.owner.set(None);
        }
        if !self.is_inherited() {
            self.link.leave();
        }
    }
}

fn error(
    ruby: &Ruby,
    class: Opaque<magnus::ExceptionClass>,
    message: impl Into<std::borrow::Cow<'static, str>>,
) -> Error {
    Error::new(ruby.get_inner(class), message)
}

fn disposed(ruby: &Ruby, classes: &Classes) -> Error {
    error(ruby, classes.disposed_error, "disposed context")
}

/// V8 cannot replace the threads that a fork leaves behind.
pub fn check_fork(ruby: &Ruby, classes: &Classes) -> Result<(), Error> {
    if platform::inherited_without_threads() {
        let message = "V8 started before this process was forked, and its threads are missing here. Call \
                       Platform.set_flags!(:single_threaded) in the parent before it creates a Context or \
                       Snapshot";
        return Err(error(ruby, classes.fork_error, message));
    }
    Ok(())
}

fn in_use_during_fork(ruby: &Ruby, classes: &Classes) -> Error {
    error(ruby, classes.fork_error, "the context was in use when this process was forked")
}

pub fn check_string(ruby: &Ruby, value: Value) -> Result<RString, Error> {
    RString::from_value(value).ok_or_else(|| wrong_type(ruby, value, "String"))
}

fn wrong_type(ruby: &Ruby, value: Value, expected: &str) -> Error {
    let class = if value.is_nil() { "nil".into() } else { rb::class_name(value) };
    Error::new(ruby.exception_type_error(), format!("wrong argument type {class} (expected {expected})"))
}

fn option(ruby: &Ruby, name: &str, value: Value, limit: i64) -> Result<u64, Error> {
    let integer = Integer::from_value(value).ok_or_else(|| wrong_type(ruby, value, "Integer"))?;
    let valid = integer.to_i64().ok().filter(|value| (0..=limit).contains(value));
    valid
        .map(|value| value as u64)
        .ok_or_else(|| Error::new(ruby.exception_arg_error(), format!("bad {name}")))
}

fn boolean(ruby: &Ruby, name: &str, value: Value) -> Result<bool, Error> {
    if value.is_kind_of(ruby.class_true_class()) || value.is_kind_of(ruby.class_false_class()) {
        return Ok(value.to_bool());
    }
    Err(Error::new(ruby.exception_arg_error(), format!("{name} must be true or false")))
}

/// What a request may do to the time limit.
#[derive(PartialEq)]
enum Limit {
    None,
    Timeout,
    /// A pump has no limit of its own, but gets one if a callback times out in it.
    Pump,
}

impl Context {
    pub fn initialize(ruby: &Ruby, this: Obj<Self>, args: &[Value]) -> Result<(), Error> {
        let classes = Classes::get(ruby)?;
        match *this.state.borrow() {
            State::New => {}
            State::Ready(_) => return Err(error(ruby, classes.error, "context already initialized")),
            State::Disposed => return Err(disposed(ruby, classes)),
        }
        let args = scan_args::<(), (), (), (), RHash, ()>(args)?;
        let mut options = Options::default();
        let mut idle_gc = None;
        args.keywords.foreach(|key: magnus::Symbol, value: Value| {
            match &*key.name()? {
                "timeout" => {
                    let timeout = option(ruby, "timeout", value, i32::MAX as i64)?;
                    this.timeout.set((timeout > 0).then(|| Duration::from_millis(timeout)));
                }
                "max_memory" => {
                    options.max_memory = option(ruby, "max_memory", value, u32::MAX as i64 - 1)? as usize;
                }
                "ensure_gc_after_idle" => {
                    let idle = option(ruby, "ensure_gc_after_idle", value, i32::MAX as i64)?;
                    idle_gc = (idle > 0).then(|| Duration::from_millis(idle));
                }
                "marshal_stack_depth" => {
                    Integer::from_value(value).ok_or_else(|| wrong_type(ruby, value, "Integer"))?;
                }
                "snapshot" if value.is_nil() => {}
                "snapshot" => {
                    let snapshot =
                        <&Snapshot>::try_convert(value).map_err(|_| wrong_type(ruby, value, "Snapshot"))?;
                    options.snapshot = snapshot.blob();
                }
                "raise_on_unhandled_rejection" => options.raise_on_unhandled_rejection = value.to_bool(),
                "capture_error_values" => {
                    options.capture_error_values = boolean(ruby, "capture_error_values", value)?;
                }
                "source_maps" => {
                    if boolean(ruby, "source_maps", value)? {
                        let class: RClass = ruby.get_inner(classes.context).const_get("SourceMaps")?;
                        let maps = class.new_instance(())?;
                        // `Context#load` reads it.
                        this.funcall::<_, _, Value>("instance_variable_set", ("@source_maps", maps))?;
                        this.source_maps.set(Some(maps.into()));
                    }
                }
                "verbose_exceptions" => {}
                name => {
                    return Err(error(ruby, classes.runtime_error, format!("bad keyword: {name}")));
                }
            }
            Ok(magnus::r_hash::ForEach::Continue)
        })?;

        check_fork(ruby, classes)?;
        let _operation = Operation::start(ruby, false)?;
        this.procs.set(Some(ruby.ary_new().into()));
        this.exceptions.set(Some(ruby.hash_new().into()));
        let engine = Arc::new(Engine::default());
        let link = engine::start_worker(&engine, Some(options), idle_gc)
            .map_err(|e| error(ruby, classes.runtime_error, format!("Context.initialize: {e}")))?;
        let made = rb::without_gvl_uninterrupted(|| link.wait_event(0, None, &|| false));
        let worker = Worker { engine, link, idle_gc, generation: platform::generation() };
        if let Some(Event::Reply(Err(failure))) = made {
            return Err(this.raise(ruby, classes, failure));
        }
        *this.state.borrow_mut() = State::Ready(worker);
        Ok(())
    }

    /// The engine and the link to its worker. Starts a new worker after a fork, because threads
    /// do not survive one.
    fn worker(&self, ruby: &Ruby, classes: &Classes) -> Result<(Arc<Engine>, Arc<Link>), Error> {
        match &mut *self.state.borrow_mut() {
            State::New => Err(error(ruby, classes.error, "uninitialized context")),
            State::Disposed => Err(disposed(ruby, classes)),
            State::Ready(worker) => {
                check_fork(ruby, classes)?;
                if worker.generation != platform::generation() {
                    if worker.engine.abandoned() {
                        return Err(in_use_during_fork(ruby, classes));
                    }
                    worker.link = engine::start_worker(&worker.engine, None, worker.idle_gc)
                        .map_err(|e| error(ruby, classes.runtime_error, format!("after fork: {e}")))?;
                    worker.generation = platform::generation();
                    self.owner.set(None);
                    self.deadline.set(None);
                    self.pumping.set(false);
                }
                Ok((worker.engine.clone(), worker.link.clone()))
            }
        }
    }

    fn enter(&self, ruby: &Ruby, classes: &Classes, link: Arc<Link>) -> Result<Turn<'_>, Error> {
        let thread = ruby.thread_current();
        loop {
            match link.enter(thread.as_raw() as usize) {
                Enter::Closed => return Err(disposed(ruby, classes)),
                Enter::Busy => {
                    rb::without_gvl(|stop| link.wait_until_free(stop), &|| link.wake_ruby());
                    ruby.thread_check_ints()?;
                }
                Enter::Entered => {
                    let outermost = self.owner.get().is_none();
                    if outermost {
                        self.owner.set(Some(thread.into()));
                    }
                    return Ok(Turn { context: self, link, outermost, generation: platform::generation() });
                }
            }
        }
    }

    fn request(
        &self,
        ruby: &Ruby,
        classes: &Classes,
        limit: Limit,
        request: Request,
    ) -> Result<Payload, Error> {
        self.worker(ruby, classes)?;
        let _operation = Operation::start(ruby, false)?;
        // A wait for a pause can end in a forked child or after a `dispose`.
        let (engine, link) = self.worker(ruby, classes)?;
        let turn = self.enter(ruby, classes, link)?;
        let link = &turn.link;
        self.warn_about_recursion(ruby, link)?;

        let owns_deadline =
            limit == Limit::Timeout && self.deadline.get().is_none() && self.timeout.get().is_some();
        if owns_deadline {
            self.deadline.set(self.timeout.get().map(|timeout| Instant::now() + timeout));
        }
        let owns_pump = limit == Limit::Pump && self.deadline.get().is_none() && !self.pumping.get();
        if owns_pump {
            self.pumping.set(true);
        }

        let ticket = link.submit(request);
        let reply = self.converse(ruby, classes, &engine, &turn, ticket);
        if turn.is_inherited() {
            return Err(reply.err().unwrap_or_else(|| in_use_during_fork(ruby, classes)));
        }
        if reply.is_err() {
            abandon(&engine, link, ticket);
            if turn.outermost {
                // Whoever asked for a stop meant the script that Ruby has just left.
                engine.control.clear();
            }
        }

        if owns_deadline {
            let expired = self.deadline.take().is_some_and(|deadline| deadline <= Instant::now());
            engine.control.withdraw(Reason::Deadline);
            if expired && self.pumping.get() {
                // The rest of the pump gets one more timeout, or it could run forever.
                self.deadline.set(self.timeout.get().map(|timeout| Instant::now() + timeout));
            }
        }
        if owns_pump {
            self.pumping.set(false);
            self.deadline.set(None);
            engine.control.withdraw(Reason::Deadline);
        }
        if let Ok(Err(Failure::Script { kind: Kind::Terminated, .. })) = reply
            && link.is_closing()
        {
            return Err(disposed(ruby, classes));
        }
        let result = reply.and_then(|reply| reply.map_err(|failure| self.raise(ruby, classes, failure)));
        if turn.outermost
            && let Some(exceptions) = self.exceptions.get()
        {
            let exceptions = ruby.get_inner(exceptions);
            if !exceptions.is_empty() {
                exceptions.clear()?;
            }
        }
        result
    }

    fn warn_about_recursion(&self, ruby: &Ruby, link: &Link) -> Result<(), Error> {
        const EVERY: usize = 50;
        let depth = link.depth() - 1;
        if depth > 0 && depth.is_multiple_of(EVERY) {
            let message = format!("mini_racer: deep js->ruby->js recursion, depth={depth}");
            let module: RModule = ruby.class_object().const_get("MiniRacer")?;
            module.funcall::<_, _, Value>("log_warning", (message,))?;
        }
        Ok(())
    }

    /// Answers callbacks until the reply arrives. An `Err` means that Ruby has to unwind.
    fn converse(
        &self,
        ruby: &Ruby,
        classes: &Classes,
        engine: &Engine,
        turn: &Turn<'_>,
        ticket: Ticket,
    ) -> Result<Reply, Error> {
        let link = &turn.link;
        loop {
            match self.next_event(ruby, engine, link, ticket)? {
                Event::Reply(reply) => return Ok(reply),
                Event::Callback { callback, arguments } => {
                    let answer = convert::load_arguments(ruby, classes, &arguments)
                        .and_then(|arguments| self.call_proc(ruby, classes, callback, arguments));
                    let answer = match answer {
                        Ok(bytes) => Ok(bytes),
                        Err(error) => Err(self.store_exception(ruby, error)?),
                    };
                    if turn.is_inherited() {
                        return Err(in_use_during_fork(ruby, classes));
                    }
                    if link.is_closing() {
                        // The worker does not wait for answers any more. Its reply is on the way.
                        continue;
                    }
                    if !link.is_innermost(ticket) {
                        let message = "a callback returned while another fiber was using the context";
                        return Err(error(ruby, classes.error, message));
                    }
                    self.check_deadline(engine);
                    link.answer(ticket, answer);
                }
            }
        }
    }

    fn check_deadline(&self, engine: &Engine) -> bool {
        let expired = self.deadline.get().is_some_and(|deadline| deadline <= Instant::now());
        if expired {
            engine.control.terminate(Reason::Deadline);
        }
        expired
    }

    fn next_event(&self, ruby: &Ruby, engine: &Engine, link: &Link, ticket: Ticket) -> Result<Event, Error> {
        loop {
            let deadline = if self.check_deadline(engine) { None } else { self.deadline.get() };
            let wait = |stop: &dyn Fn() -> bool| {
                let event = link.wait_event(ticket, deadline, stop);
                if event.is_none() && deadline.is_some_and(|deadline| deadline <= Instant::now()) {
                    engine.control.terminate(Reason::Deadline);
                    return link.wait_event(ticket, None, stop);
                }
                event
            };
            if let Some(Some(event)) = rb::without_gvl(wait, &|| link.wake_ruby()) {
                return Ok(event);
            }
            ruby.thread_check_ints()?;
        }
    }

    fn call_proc(
        &self,
        ruby: &Ruby,
        classes: &Classes,
        id: u32,
        arguments: RArray,
    ) -> Result<Vec<u8>, Error> {
        let procs = self.procs.get().map(|procs| ruby.get_inner(procs));
        let callback: Value = match procs {
            Some(procs) => procs.entry(id as isize)?,
            None => ruby.qnil().as_value(),
        };
        let result = rb::call(callback, arguments)?;
        convert::dump(ruby, classes, result).map_err(|failure| match failure {
            DumpError::Raised(error) => error,
            DumpError::Unsupported(message) => error(ruby, classes.internal_error, message),
        })
    }

    /// Keeps the exception for `raise`. Passes on what a script must not catch, such as `throw`,
    /// `Thread#kill`, `Interrupt`, `SystemExit` and the exception that `Timeout` uses.
    fn store_exception(&self, ruby: &Ruby, error: Error) -> Result<CallbackError, Error> {
        let exception: Exception = match error.error_type() {
            ErrorType::Jump(_) => return Err(error),
            ErrorType::Exception(exception) => *exception,
            ErrorType::Error(class, message) => class.new_instance((message.as_ref(),))?,
        };
        if !exception.is_kind_of(ruby.exception_standard_error())
            && !exception.is_kind_of(ruby.exception_script_error())
        {
            return Err(exception.into());
        }
        let id = self.last_exception.get().wrapping_add(1);
        self.last_exception.set(id);
        if let Some(exceptions) = self.exceptions.get() {
            ruby.get_inner(exceptions).aset(id, exception)?;
        }
        let message = match exception.funcall::<_, _, RString>("to_s", ()) {
            Ok(message) => rb::bytes(message),
            Err(error) if matches!(error.error_type(), ErrorType::Jump(_)) => return Err(error),
            Err(_) => b"Ruby exception".to_vec(),
        };
        Ok(CallbackError { exception: Some(id), message })
    }

    fn raise(&self, ruby: &Ruby, classes: &Classes, failure: Failure) -> Error {
        match failure {
            Failure::Ruby(id) => {
                let exceptions = self.exceptions.get().map(|e| ruby.get_inner(e));
                match exceptions.and_then(|e| e.get(id)).and_then(Exception::from_value) {
                    Some(exception) => exception.into(),
                    None => error(ruby, classes.runtime_error, "Ruby exception"),
                }
            }
            Failure::Script { kind, message, stack, value } => {
                let class = ruby.get_inner(classes.for_kind(kind));
                let made = if matches!(kind, Kind::Runtime | Kind::Refused) {
                    class.new_instance((
                        message,
                        stack,
                        self.source_maps.get().map(|maps| ruby.get_inner(maps)),
                    ))
                } else {
                    class.new_instance((message,))
                };
                let captured = |exception: Exception| match value {
                    Some(value) => attach_value(ruby, exception, value),
                    None => Ok(exception),
                };
                made.and_then(captured).map_or_else(|error| error, Error::from)
            }
        }
    }

    fn value(&self, ruby: &Ruby, classes: &Classes, payload: Payload) -> Result<Value, Error> {
        Ok(match payload {
            Payload::Nothing => ruby.qnil().as_value(),
            Payload::Bool(value) => value.into_value_with(ruby),
            Payload::Value(data) => convert::load(ruby, classes, &data)?,
            Payload::Bytes(bytes) => ruby.enc_str_new(&bytes, ruby.utf8_encindex()).as_value(),
            Payload::Stats(stats) => {
                let hash = ruby.hash_new();
                for (name, value) in stats {
                    hash.aset(ruby.to_symbol(name), value)?;
                }
                hash.as_value()
            }
        })
    }

    fn perform(ruby: &Ruby, this: &Self, limit: Limit, request: Request) -> Result<Value, Error> {
        let classes = Classes::get(ruby)?;
        let payload = this.request(ruby, classes, limit, request)?;
        this.value(ruby, classes, payload)
    }

    fn eval_with(ruby: &Ruby, this: &Self, args: &[Value], wait: bool) -> Result<Value, Error> {
        let classes = Classes::get(ruby)?;
        let args = scan_args::<(Value,), (), (), (), RHash, ()>(args)?;
        let mut source = check_string(ruby, args.required.0)?;
        let filename = match args.keywords.get(ruby.to_symbol("filename")) {
            Some(name) if !name.is_nil() => {
                let name = check_string(ruby, name)?;
                if let Some(maps) = this.source_maps.get() {
                    source = ruby.get_inner(maps).funcall("register", (name, source))?;
                }
                convert::text(classes, name)
            }
            _ => Text::Utf8(b"<eval>".to_vec()),
        };
        let module = args.keywords.get(ruby.to_symbol("module")).is_some_and(|module| module.to_bool());
        if module && !wait {
            return Err(Error::new(ruby.exception_arg_error(), "module: true requires eval_await"));
        }
        let source = convert::text(classes, source);
        Self::perform(ruby, this, Limit::Timeout, Request::Eval { source, filename, wait, module })
    }

    pub fn eval(ruby: &Ruby, this: &Self, args: &[Value]) -> Result<Value, Error> {
        Self::eval_with(ruby, this, args, false)
    }

    pub fn eval_await(ruby: &Ruby, this: &Self, args: &[Value]) -> Result<Value, Error> {
        Self::eval_with(ruby, this, args, true)
    }

    fn call_with(ruby: &Ruby, this: &Self, args: &[Value], wait: bool) -> Result<Value, Error> {
        let classes = Classes::get(ruby)?;
        let args = scan_args::<(Value,), (), RArray, (), (), ()>(args)?;
        let path = convert::text(classes, check_string(ruby, args.required.0)?);
        let arguments =
            convert::dump(ruby, classes, args.splat.as_value()).map_err(|failure| match failure {
                DumpError::Raised(error) => error,
                DumpError::Unsupported(message) => {
                    error(ruby, classes.runtime_error, format!("Context.call: {message}"))
                }
            })?;
        Self::perform(ruby, this, Limit::Timeout, Request::Call { path, arguments, wait })
    }

    pub fn call(ruby: &Ruby, this: &Self, args: &[Value]) -> Result<Value, Error> {
        Self::call_with(ruby, this, args, false)
    }

    pub fn call_await(ruby: &Ruby, this: &Self, args: &[Value]) -> Result<Value, Error> {
        Self::call_with(ruby, this, args, true)
    }

    pub fn attach(ruby: &Ruby, this: &Self, path: Value, callback: Value) -> Result<(), Error> {
        let classes = Classes::get(ruby)?;
        this.worker(ruby, classes)?;
        let path = convert::text(classes, check_string(ruby, path)?);
        let Some(procs) = this.procs.get().map(|procs| ruby.get_inner(procs)) else {
            return Err(error(ruby, classes.error, "uninitialized context"));
        };
        let id = u32::try_from(procs.len())
            .map_err(|_| error(ruby, classes.runtime_error, "too many callbacks"))?;
        procs.push(callback)?;
        Self::perform(ruby, this, Limit::None, Request::Attach { path, callback: id }).map(drop)
    }

    pub fn stop(ruby: &Ruby, this: &Self) -> Result<(), Error> {
        let classes = Classes::get(ruby)?;
        let engine = this.worker(ruby, classes)?.0;
        // The isolate has a lock that a V8 thread could hold.
        rb::without_gvl_uninterrupted(|| engine.control.terminate(Reason::Stop));
        Ok(())
    }

    pub fn dispose(ruby: &Ruby, this: &Self) -> Result<(), Error> {
        let classes = Classes::get(ruby)?;
        let ready = matches!(*this.state.borrow(), State::Ready(_));
        if !ready || platform::inherited_without_threads() {
            *this.state.borrow_mut() = State::Disposed;
            return Ok(());
        }
        let _operation = Operation::start(ruby, true)?;
        let (engine, link) = match this.worker(ruby, classes) {
            Err(_) if matches!(*this.state.borrow(), State::Disposed) => return Ok(()),
            worker => worker?,
        };
        if link.owned_by(ruby.thread_current().as_raw() as usize) {
            return Err(error(ruby, classes.runtime_error, "context dispose: context is busy"));
        }
        if link.close() {
            engine.control.terminate(Reason::Stop);
        }
        while rb::without_gvl(|stop| link.wait_closed(stop), &|| link.wake_ruby()) != Some(true) {
            ruby.thread_check_ints()?;
        }
        *this.state.borrow_mut() = State::Disposed;
        if let Some(procs) = this.procs.take() {
            ruby.get_inner(procs).clear()?;
        }
        // Contexts share the maps, which stay in memory as long as one context uses them.
        if let Some(maps) = this.source_maps.take() {
            ruby.get_inner(maps).funcall::<_, _, Value>("clear", ())?;
        }
        Ok(())
    }

    pub fn heap_stats(ruby: &Ruby, this: &Self) -> Result<Value, Error> {
        Self::perform(ruby, this, Limit::None, Request::HeapStats)
    }

    pub fn heap_snapshot(ruby: &Ruby, this: &Self) -> Result<Value, Error> {
        Self::perform(ruby, this, Limit::None, Request::HeapSnapshot)
    }

    pub fn perform_microtask_checkpoint(ruby: &Ruby, this: &Self) -> Result<Value, Error> {
        Self::perform(ruby, this, Limit::None, Request::MicrotaskCheckpoint)
    }

    pub fn pump_message_loop(ruby: &Ruby, this: &Self) -> Result<Value, Error> {
        Self::perform(ruby, this, Limit::Pump, Request::PumpMessageLoop)
    }

    pub fn low_memory_notification(ruby: &Ruby, this: &Self) -> Result<Value, Error> {
        Self::perform(ruby, this, Limit::None, Request::LowMemory)
    }
}

/// Leaves the value out if it cannot be converted. An exception from another thread waits until
/// this is done, so that it is not taken for a failed conversion.
fn attach_value(ruby: &Ruby, exception: Exception, value: Data) -> Result<Exception, Error> {
    let mask = ruby.hash_new();
    mask.aset(ruby.class_object(), ruby.to_symbol("never"))?;
    let convert = ruby.proc_from_fn(move |ruby, _, _| -> Result<RArray, Error> {
        match convert::load(ruby, Classes::get(ruby)?, &value) {
            Ok(value) => Ok(ruby.ary_new_from_values(&[value])),
            Err(error) if error.is_kind_of(ruby.exception_standard_error()) => Ok(ruby.ary_new()),
            Err(error) => Err(error),
        }
    });
    let thread = ruby.class_thread();
    let converted: RArray = thread.funcall_with_block("handle_interrupt", (mask,), convert)?;
    if !converted.is_empty() {
        let value: Value = converted.entry(0)?;
        exception.funcall::<_, _, Value>("instance_variable_set", ("@error_value", value))?;
    }
    Ok(exception)
}

/// Makes the worker finish a request that Ruby no longer wants, so it can take the next one.
fn abandon(engine: &Engine, link: &Link, ticket: Ticket) {
    rb::without_gvl_uninterrupted(|| {
        engine.control.terminate(Reason::Unwind);
        link.refuse(ticket);
        while !matches!(link.wait_event(ticket, None, &|| false), Some(Event::Reply(_))) {}
        engine.control.withdraw(Reason::Unwind);
    });
}
