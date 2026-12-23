//! Calls from JavaScript to Ruby.

use std::panic::{AssertUnwindSafe, catch_unwind};
use std::rc::Rc;

use super::control::Reason;
use super::isolate::Host;
use super::link::Reentry;
use super::message::{CallbackError, Event, Text};
use super::script::{new_string, resolve, throw_error};
use super::value;

/// Defines a function that calls Ruby at `path`, and any objects missing on the way to it.
pub fn attach(scope: &mut v8::PinScope<'_, '_>, path: &Text, callback: u32) -> Option<()> {
    let (object, key) = resolve(scope, path, true)?;
    let id = v8::Integer::new_from_unsigned(scope, callback).into();
    let function = v8::Function::builder(on_call).data(id).build(scope)?;
    object.set(scope, key.into(), function.into()).filter(|done| *done).map(drop)
}

fn on_call<'s>(
    scope: &mut v8::PinScope<'s, '_>,
    arguments: v8::FunctionCallbackArguments<'s>,
    mut result: v8::ReturnValue,
) {
    // A panic must not unwind into V8.
    let called = catch_unwind(AssertUnwindSafe(|| {
        let host = scope.get_slot::<Rc<Host>>()?.clone();
        call_ruby(&host, scope, &arguments, &mut result)
    }));
    if called.is_err() {
        throw_error(scope, "internal error");
    }
}

/// `None` means that an exception is pending.
fn call_ruby<'s>(
    host: &Host,
    scope: &mut v8::PinScope<'s, '_>,
    arguments: &v8::FunctionCallbackArguments<'s>,
    result: &mut v8::ReturnValue,
) -> Option<()> {
    let callback = arguments.data().uint32_value(scope)?;
    let arguments = {
        let mut functions = value::Functions::default();
        let values: Vec<_> = (0..arguments.length())
            .map(|i| value::simplify(scope, arguments.get(i), &mut functions))
            .collect();
        let list = v8::Array::new_with_elements(scope, &values).into();
        functions.write(scope, list, |scope, list| value::write(scope, list)).ok()?
    };

    let link = host.link();
    let ticket = host.ticket.get();
    link.emit(ticket, Event::Callback { callback, arguments });
    let answer = loop {
        match link.wait_in_callback(ticket) {
            Reentry::Answer(answer) => break answer,
            Reentry::Request(nested, request) => {
                let reply = host.dispatch(scope, nested, request);
                link.emit(nested, Event::Reply(reply));
            }
        }
    };
    match answer {
        Ok(bytes) => {
            let value = value::read(scope, &bytes)?;
            result.set(value);
        }
        Err(error) => {
            if link.is_closing() {
                // `dispose` may not have asked for the stop yet.
                host.control.terminate(Reason::Stop);
            }
            throw_ruby_exception(host, scope, error)?;
        }
    }
    Some(())
}

fn throw_ruby_exception(host: &Host, scope: &mut v8::PinScope<'_, '_>, error: CallbackError) -> Option<()> {
    let message =
        new_string(scope, &Text::Utf8(error.message)).or_else(|| v8::String::new(scope, "Ruby exception"))?;
    let exception = v8::Exception::error(scope, message);
    if let Some(id) = error.exception {
        let key = v8::Local::new(scope, &host.exception_key);
        host.last_exception.set(id);
        let id = v8::Integer::new_from_unsigned(scope, id).into();
        exception.to_object(scope)?.set_private(scope, key, id);
    }
    scope.throw_exception(exception);
    Some(())
}

/// Which Ruby exception `throw_ruby_exception` made this value for, if Ruby still has it.
pub fn ruby_exception(
    host: &Host,
    scope: &v8::PinScope<'_, '_>,
    exception: v8::Local<v8::Value>,
) -> Option<u32> {
    let object = v8::Local::<v8::Object>::try_from(exception).ok()?;
    let key = v8::Local::new(scope, &host.exception_key);
    let id = object.get_private(scope, key)?;
    let id = v8::Local::<v8::Uint32>::try_from(id).ok()?.value();
    let newer = id.wrapping_sub(host.forgotten_exception.get()) as i32;
    (newer > 0).then_some(id)
}
