//! Running scripts and functions, and turning what they throw into a `Failure`.

use super::isolate::Host;
use super::message::{Data, Failure, Kind, Payload, Reply, Text};
use super::value::{Functions, Unwritten};
use super::{callback, control::Reason, thrown, value};

type Caught<'p, 't, 's, 'i> = v8::PinnedRef<'p, v8::TryCatch<'t, 's, v8::HandleScope<'i>>>;

pub fn new_string<'s>(scope: &v8::PinScope<'s, '_, ()>, text: &Text) -> Option<v8::Local<'s, v8::String>> {
    let kind = v8::NewStringType::Normal;
    match text {
        Text::Utf8(bytes) => v8::String::new_from_utf8(scope, bytes, kind),
        Text::Latin1(bytes) => v8::String::new_from_one_byte(scope, bytes, kind),
        Text::Utf16(units) => v8::String::new_from_two_byte(scope, units, kind),
    }
}

pub fn origin<'s>(
    scope: &v8::PinScope<'s, '_>,
    name: v8::Local<'s, v8::String>,
    module: bool,
) -> v8::ScriptOrigin<'s> {
    v8::ScriptOrigin::new(scope, name.into(), 0, 0, false, -1, None, false, false, module, None)
}

/// "file:line:column"
pub fn describe_position(scope: &v8::PinScope<'_, '_>, message: v8::Local<v8::Message>) -> Option<String> {
    let name = message.get_script_resource_name(scope)?.to_string(scope)?.to_rust_string_lossy(scope);
    let line = message.get_line_number(scope).unwrap_or(0);
    Some(format!("{name}:{line}:{}", message.get_start_column()))
}

pub fn throw_error(scope: &v8::PinScope<'_, '_>, message: &str) {
    if let Some(message) = v8::String::new(scope, message) {
        let error = v8::Exception::error(scope, message);
        scope.throw_exception(error);
    }
}

/// Looks up all but the last part of a path like "a.b.c".
pub fn resolve<'s>(
    scope: &v8::PinScope<'s, '_>,
    path: &Text,
    create: bool,
) -> Option<(v8::Local<'s, v8::Object>, v8::Local<'s, v8::String>)> {
    let path = new_string(scope, path)?.to_rust_string_lossy(scope);
    let mut object = scope.get_current_context().global(scope);
    let mut parts = path.split('.').peekable();
    while let Some(part) = parts.next() {
        let key = v8::String::new(scope, part)?;
        if parts.peek().is_none() {
            return Some((object, key));
        }
        let value = object.get(scope, key.into())?;
        object = if create && !value.is_object() {
            let created = v8::Object::new(scope);
            object.set(scope, key.into(), created.into())?;
            created
        } else {
            value.to_object(scope)?
        };
    }
    None
}

pub fn eval(
    host: &Host,
    scope: &mut v8::PinScope<'_, '_>,
    source: &Text,
    filename: &Text,
    wait: bool,
    module: bool,
) -> Reply {
    evaluate(host, scope, wait, |scope, kind| {
        let name = new_string(scope, filename)?;
        let source = new_string(scope, source)?;
        let origin = origin(scope, name, module);
        *kind = Kind::Parse;
        if module {
            return super::module::run(host, scope, source, &origin, kind);
        }
        let script = v8::Script::compile(scope, source, Some(&origin))?;
        *kind = Kind::Runtime;
        let result = host.with_checkpoint(scope, |scope| script.run(scope))?;
        Outcome::settle(host, scope, result, wait)
    })
}

pub fn call(
    host: &Host,
    scope: &mut v8::PinScope<'_, '_>,
    path: &Text,
    arguments: &[u8],
    wait: bool,
) -> Reply {
    evaluate(host, scope, wait, |scope, kind| {
        let arguments: v8::Local<v8::Array> = value::read(scope, arguments)?.try_into().ok()?;
        *kind = Kind::Runtime;
        let (object, key) = resolve(scope, path, false)?;
        let function = object.get(scope, key.into())?;
        let Ok(function) = v8::Local::<v8::Function>::try_from(function) else {
            *kind = Kind::Refused;
            let message = v8::String::new(scope, "not a function")?;
            let error = v8::Exception::type_error(scope, message);
            scope.throw_exception(error);
            return None;
        };
        let arguments: Option<Vec<_>> =
            (0..arguments.length()).map(|i| arguments.get_index(scope, i)).collect();
        let arguments = arguments?;
        let result = host.with_checkpoint(scope, |scope| function.call(scope, object.into(), &arguments))?;
        Outcome::settle(host, scope, result, wait)
    })
}

/// The reply for a request that is not an evaluation but caught an exception from JavaScript.
pub fn fail(host: &Host, scope: &mut Caught<'_, '_, '_, '_>) -> Reply {
    finish(host, scope, false, Err(Kind::Runtime))
}

/// What an evaluation returns to Ruby.
#[derive(Clone, Copy)]
pub struct Outcome<'s> {
    pub value: v8::Local<'s, v8::Value>,
    pub functions: Functions<'s>,
}

impl<'s> Outcome<'s> {
    fn settle(
        host: &Host,
        scope: &mut v8::PinScope<'s, '_>,
        result: v8::Local<'s, v8::Value>,
        wait: bool,
    ) -> Option<Self> {
        let result = if wait { host.settle(scope, result)? } else { result };
        let mut functions = Functions::default();
        let value = value::simplify(scope, result, &mut functions);
        Some(Outcome { value, functions })
    }
}

fn evaluate(
    host: &Host,
    scope: &mut v8::PinScope<'_, '_>,
    wait: bool,
    run: impl for<'s> FnOnce(&mut v8::PinScope<'s, '_>, &mut Kind) -> Option<Outcome<'s>>,
) -> Reply {
    let frame = host.enter();
    v8::tc_scope!(let scope, scope);
    let mut kind = Kind::Internal;
    let result = if wait && (frame.nested || host.attaching()) {
        // V8 does not run promise jobs inside promise jobs, so this could wait forever.
        kind = Kind::Refused;
        throw_error(scope, "nested call_await/eval_await is not supported");
        None
    } else {
        run(scope, &mut kind)
    };
    finish(host, scope, frame.nested, result.ok_or(kind))
}

/// Turns the outcome into a reply. Error formatting and getters can run scripts, which can
/// throw or be stopped again, so this repeats until a reply is ready.
fn finish<'s>(
    host: &Host,
    scope: &mut Caught<'_, '_, 's, '_>,
    nested: bool,
    mut outcome: Result<Outcome<'s>, Kind>,
) -> Reply {
    let mut keep_stopping = false;
    let reply = loop {
        let mut stopped = false;
        if let Some(kind) = host.absorb_stop(scope, nested) {
            outcome = Err(kind);
            stopped = true;
        }
        if outcome.is_ok() && !scope.has_caught() {
            host.throw_unhandled_rejection(scope);
        }
        if let Some(id) = scope.exception().and_then(|e| callback::ruby_exception(host, scope, e)) {
            keep_stopping |= stopped;
            break Err(Failure::Ruby(id));
        }
        if !stopped && host.memory.take_exhausted() {
            outcome = Err(Kind::OutOfMemory);
            if nested {
                host.control.terminate(Reason::Memory);
                host.absorb_stop(scope, nested);
                stopped = true;
            }
        }
        if outcome.is_ok() && scope.has_caught() {
            outcome = Err(Kind::Runtime);
        }
        let reply = match outcome {
            Ok(result) => serialize(host, scope, result),
            Err(kind) => Some(Err(describe(host, scope, kind))),
        };
        keep_stopping |= stopped;
        let stopped_now =
            if stopped && nested { scope.is_execution_terminating() } else { host.stopping(scope) };
        // A stop that came after the script had finished is too late.
        let finished = outcome.is_ok() && matches!(reply, Some(Ok(_)));
        if stopped_now && (nested || !finished || host.control.pending().has(Reason::Memory)) {
            continue;
        }
        let Some(reply) = reply else {
            if scope.has_caught() {
                continue;
            }
            break Err(Failure::internal("unexpected failure"));
        };
        let check = matches!(outcome, Ok(_) | Err(Kind::Runtime | Kind::Refused));
        if check && host.memory.exceeded(scope, true) {
            host.control.terminate(Reason::Memory);
            continue;
        }
        // A getter can reject a promise while the result is written.
        if outcome.is_ok() && host.throw_unhandled_rejection(scope) {
            continue;
        }
        break reply;
    };
    if nested {
        if keep_stopping {
            scope.terminate_execution();
        }
    } else if host.stopping(scope) {
        host.control.take();
        scope.cancel_terminate_execution();
    }
    reply
}

/// `None` means that the scope has caught an exception.
fn serialize<'s>(
    host: &Host,
    scope: &mut Caught<'_, '_, 's, '_>,
    Outcome { value, functions }: Outcome<'s>,
) -> Option<Reply> {
    let message = {
        v8::tc_scope!(let scope, scope);
        let written = functions.write(scope, value, |scope, value| value::write_or_strip(host, scope, value));
        let failure = match written {
            Ok(data) => return Some(Ok(Payload::Value(data))),
            Err(failure) => failure,
        };
        let message = if failure == Unwritten::Thrown || host.stopping(scope) || !scope.can_continue() {
            None
        } else {
            scope.exception().and_then(|e| e.to_string(scope)).map(|m| m.to_rust_string_lossy(scope))
        };
        match message {
            Some(message) => message,
            None => {
                scope.rethrow();
                return None;
            }
        }
    };
    let error = v8::Object::new(scope);
    let (key, message) = (v8::String::new(scope, "error")?, v8::String::new(scope, &message)?);
    error.create_data_property(scope, key.into(), message.into())?;
    let bytes = value::write(scope, error.into()).ok()?;
    Some(Ok(Payload::Value(Data { bytes, functions: false })))
}

fn describe(host: &Host, scope: &mut Caught<'_, '_, '_, '_>, kind: Kind) -> Failure {
    match kind {
        Kind::OutOfMemory => Failure::new(kind, "out of memory"),
        Kind::Terminated => Failure::terminated(),
        Kind::Parse => Failure::new(kind, describe_syntax_error(scope)),
        Kind::Runtime | Kind::Refused | Kind::Internal => {
            // The script's code for formatting can throw something else.
            let thrown = scope.exception();
            let stack = scope.stack_trace();
            let (message, frames) = describe_exception(scope, stack);
            let wanted = host.capture_error_values && kind == Kind::Runtime;
            let value = thrown.filter(|_| wanted).and_then(|thrown| thrown::copy(host, scope, thrown, stack));
            Failure::Script { kind, message, stack: frames, value }
        }
    }
}

fn describe_syntax_error(scope: &mut Caught<'_, '_, '_, '_>) -> String {
    let message = scope.message().and_then(|message| {
        let position = describe_position(scope, message)?;
        Some(format!("{} at {position}", message.get(scope).to_rust_string_lossy(scope)))
    });
    message.unwrap_or_else(|| describe_value(scope))
}

fn describe_value(scope: &mut Caught<'_, '_, '_, '_>) -> String {
    let text = scope.exception().and_then(|e| e.to_string(scope)).map(|s| s.to_rust_string_lossy(scope));
    text.unwrap_or_else(|| "unexpected failure".into())
}

fn describe_exception(
    scope: &mut Caught<'_, '_, '_, '_>,
    stack: Option<v8::Local<v8::Value>>,
) -> (String, String) {
    let stack = stack.and_then(|s| s.to_string(scope)).map(|s| s.to_rust_string_lossy(scope));
    let Some(stack) = stack else {
        return (describe_value(scope), String::new());
    };
    // The stack starts with the error's text, which can have any number of lines. V8 captured
    // the same text when the error was thrown, so use that to find where the frames begin.
    let captured = scope.message().map(|m| m.get(scope).to_rust_string_lossy(scope)).unwrap_or_default();
    let captured = captured.strip_prefix("Uncaught ").unwrap_or(&captured);
    match stack.strip_prefix(captured) {
        Some("") => (stack, String::new()),
        Some(rest) if rest.starts_with('\n') => (captured.to_owned(), rest[1..].to_owned()),
        _ => match stack.split_once('\n') {
            Some((message, frames)) => (message.to_owned(), frames.to_owned()),
            None => (stack, String::new()),
        },
    }
}

pub fn describe_attach(host: &Host, scope: &mut Caught<'_, '_, '_, '_>) -> Failure {
    describe(host, scope, if scope.has_caught() { Kind::Refused } else { Kind::Internal })
}
