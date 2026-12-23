//! Moving values in and out of V8 in its structured clone format.

use std::cell::Cell;
use std::rc::Rc;

use v8::{ValueDeserializerHelper, ValueSerializerHelper};

use super::isolate::Host;
use super::message::Data;

#[derive(Default)]
struct Delegate {
    /// V8 rejected the value itself. Otherwise a getter threw.
    uncloneable: Rc<Cell<bool>>,
}

/// Why a value could not be written. An exception is pending in both cases.
#[derive(Clone, Copy, PartialEq)]
pub enum Unwritten {
    Thrown,
    Uncloneable,
}

impl v8::ValueSerializerImpl for Delegate {
    fn throw_data_clone_error<'s>(
        &self,
        scope: &mut v8::PinScope<'s, '_>,
        message: v8::Local<'s, v8::String>,
    ) {
        self.uncloneable.set(true);
        let error = v8::Exception::error(scope, message);
        scope.throw_exception(error);
    }

    fn get_shared_array_buffer_id<'s>(
        &self,
        scope: &mut v8::PinScope<'s, '_>,
        _buffer: v8::Local<'s, v8::SharedArrayBuffer>,
    ) -> Option<u32> {
        self.uncloneable.set(true);
        super::script::throw_error(scope, "#<SharedArrayBuffer> could not be cloned.");
        None
    }

    fn get_wasm_module_transfer_id(
        &self,
        scope: &mut v8::PinScope<'_, '_>,
        _module: v8::Local<v8::WasmModuleObject>,
    ) -> Option<u32> {
        self.uncloneable.set(true);
        super::script::throw_error(scope, "WebAssembly.Module could not be cloned.");
        None
    }
}

impl v8::ValueDeserializerImpl for Delegate {}

pub fn write(scope: &mut v8::PinScope<'_, '_>, value: v8::Local<v8::Value>) -> Result<Vec<u8>, Unwritten> {
    let delegate = Delegate::default();
    let uncloneable = delegate.uncloneable.clone();
    let serializer = v8::ValueSerializer::new(scope, Box::new(delegate));
    serializer.write_header();
    let context = scope.get_current_context();
    let written = serializer.write_value(context, value);
    // Always take the buffer, because the serializer does not free it.
    let bytes = serializer.release();
    if written.unwrap_or(false) {
        return Ok(bytes);
    }
    Err(if uncloneable.get() { Unwritten::Uncloneable } else { Unwritten::Thrown })
}

pub fn read<'s>(scope: &mut v8::PinScope<'s, '_>, bytes: &[u8]) -> Option<v8::Local<'s, v8::Value>> {
    let deserializer = v8::ValueDeserializer::new(scope, Box::<Delegate>::default(), bytes);
    let context = scope.get_current_context();
    deserializer.read_header(context)?;
    deserializer.read_value(context)
}

/// Like `write`, but leaves out nested functions if the value has any.
pub fn write_or_strip<'s>(
    host: &Host,
    scope: &mut v8::PinScope<'s, '_>,
    value: v8::Local<'s, v8::Value>,
) -> Result<Vec<u8>, Unwritten> {
    {
        v8::tc_scope!(let scope, scope);
        match write(scope, value) {
            // A second try would run the getter that threw again.
            Err(Unwritten::Uncloneable) if scope.can_continue() && scope.has_caught() => {}
            Err(failure) => {
                scope.rethrow();
                return Err(failure);
            }
            written => return written,
        }
    }
    let strip = v8::Local::new(scope, &host.strip);
    let undefined = v8::undefined(scope).into();
    let stripped = strip.call(scope, undefined, &[value]).ok_or(Unwritten::Thrown)?;
    write(scope, stripped)
}

/// Makes the marker of a `Data` when the first function needs it.
#[derive(Default, Clone, Copy)]
pub struct Functions<'s>(Option<v8::Local<'s, v8::Object>>);

impl<'s> Functions<'s> {
    fn marker(&mut self, scope: &v8::PinScope<'s, '_>) -> v8::Local<'s, v8::Value> {
        (*self.0.get_or_insert_with(|| v8::Object::new(scope))).into()
    }

    /// Writes a value whose functions went through `simplify`.
    pub fn write(
        &self,
        scope: &mut v8::PinScope<'s, '_>,
        value: v8::Local<'s, v8::Value>,
        write: impl FnOnce(&mut v8::PinScope<'s, '_>, v8::Local<'s, v8::Value>) -> Result<Vec<u8>, Unwritten>,
    ) -> Result<Data, Unwritten> {
        let value = match self.0 {
            Some(marker) => v8::Array::new_with_elements(scope, &[marker.into(), value]).into(),
            None => value,
        };
        Ok(Data { bytes: write(scope, value)?, functions: self.0.is_some() })
    }
}

/// Replaces values that structured clone rejects but that have an obvious counterpart in Ruby.
pub fn simplify<'s>(
    scope: &v8::PinScope<'s, '_>,
    mut value: v8::Local<'s, v8::Value>,
    functions: &mut Functions<'s>,
) -> v8::Local<'s, v8::Value> {
    while let Ok(proxy) = v8::Local::<v8::Proxy>::try_from(value) {
        value = proxy.get_target(scope);
    }
    if value.is_function() {
        return functions.marker(scope);
    }
    if let Ok(symbol) = v8::Local::<v8::Symbol>::try_from(value) {
        return symbol.description(scope);
    }
    if value.is_weak_map() || value.is_weak_set() || value.is_map_iterator() || value.is_set_iterator() {
        let entries = value.to_object(scope).and_then(|object| object.preview_entries(scope).0);
        if let Some(entries) = entries {
            return entries.into();
        }
    }
    value
}
