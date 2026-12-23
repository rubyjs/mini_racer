//! Copies a thrown value for Ruby without running any of the script's code.

use super::isolate::Host;
use super::message::Data;
use super::value::{self, Functions};

/// Ruby cannot read anything nested deeper.
const MAX_DEPTH: usize = 96;
const MAX_NODES: usize = 100_000;
const MAX_BYTES: usize = 16 << 20;

/// `None` if the value cannot be copied. `stack` is the thrown error's stack, already formatted.
pub fn copy<'s>(
    host: &Host,
    scope: &mut v8::PinScope<'s, '_>,
    thrown: v8::Local<'s, v8::Value>,
    stack: Option<v8::Local<'s, v8::Value>>,
) -> Option<Data> {
    if thrown.is_proxy() || host.stopping(scope) {
        return None;
    }
    let policy = scope.get_microtasks_policy();
    scope.set_microtasks_policy(v8::MicrotasksPolicy::Explicit);
    let data = {
        v8::tc_scope!(let scope, scope);
        let message = v8::String::empty(scope);
        let error = v8::Exception::error(scope, message).to_object(scope);
        let error_prototype = error.and_then(|error| error.get_prototype(scope));
        // Scripts cannot have changed the prototypes of this context.
        let context = v8::Local::new(scope, &host.safe_context);
        let scope: &mut v8::PinScope<'s, '_> = scope;
        let scope = &mut v8::ContextScope::new(scope, context);
        let copies = v8::Map::new(scope);
        let mut copier = Copier {
            host,
            stack,
            error_prototype,
            copies,
            functions: Functions::default(),
            nodes_left: MAX_NODES,
        };
        copier.value(scope, thrown, 0).and_then(|copy| {
            let write = |scope: &mut v8::PinScope<'s, '_>, copy| value::write(scope, copy);
            copier.functions.write(scope, copy, write).ok()
        })
    };
    scope.set_microtasks_policy(policy);
    data.filter(|data| data.bytes.len() <= MAX_BYTES)
}

/// `None` from any method gives up on the whole value.
struct Copier<'a, 's> {
    host: &'a Host,
    stack: Option<v8::Local<'s, v8::Value>>,
    /// The script's own `Error.prototype`.
    error_prototype: Option<v8::Local<'s, v8::Value>>,
    /// Keeps cycles and shared references intact.
    copies: v8::Local<'s, v8::Map>,
    functions: Functions<'s>,
    nodes_left: usize,
}

enum Property<'s> {
    Value(v8::Local<'s, v8::Value>),
    /// An accessor or part of a proxy.
    Unsafe,
    Missing,
}

impl<'s> Copier<'_, 's> {
    fn spend(&mut self, scope: &v8::Isolate, nodes: usize) -> Option<()> {
        self.nodes_left = self.nodes_left.checked_sub(nodes)?;
        (!self.host.stopping(scope)).then_some(())
    }

    fn value(
        &mut self,
        scope: &mut v8::PinScope<'s, '_>,
        value: v8::Local<'s, v8::Value>,
        depth: usize,
    ) -> Option<v8::Local<'s, v8::Value>> {
        self.spend(scope, 1)?;
        if depth > MAX_DEPTH {
            return None;
        }
        if value.is_proxy() {
            return Some(v8::undefined(scope).into());
        }
        if value.is_function() || value.is_symbol() {
            return Some(value::simplify(scope, value, &mut self.functions));
        }
        // V8 flattens a string before it finds out that the result is too long.
        if self.string_length(scope, value)? > MAX_BYTES {
            return None;
        }
        if v8::Local::<v8::Date>::try_from(value).is_ok_and(|date| date.value_of().is_nan()) {
            return None;
        }
        // V8 writes these without looking at their properties.
        let complete = value.is_date()
            || value.is_reg_exp()
            || value.is_array_buffer()
            || value.is_array_buffer_view()
            || value.is_boolean_object()
            || value.is_number_object()
            || value.is_big_int_object()
            || value.is_string_object();
        if complete || !value.is_object() {
            return Some(value);
        }
        if value.is_shared_array_buffer() || value.is_wasm_module_object() {
            return None;
        }
        self.object(scope, value.try_into().ok()?, depth + 1)
    }

    /// 0 for anything that is not a string or a wrapped string.
    fn string_length(
        &self,
        scope: &mut v8::PinScope<'s, '_>,
        value: v8::Local<'s, v8::Value>,
    ) -> Option<usize> {
        if let Ok(string) = v8::Local::<v8::String>::try_from(value) {
            return Some(string.length());
        }
        let Ok(object) = v8::Local::<v8::StringObject>::try_from(value) else { return Some(0) };
        let key = v8::String::new(scope, "length")?;
        match read(scope, object.into(), key.into())? {
            Property::Value(length) => Some(length.uint32_value(scope)? as usize),
            _ => None,
        }
    }

    fn object(
        &mut self,
        scope: &mut v8::PinScope<'s, '_>,
        from: v8::Local<'s, v8::Object>,
        depth: usize,
    ) -> Option<v8::Local<'s, v8::Value>> {
        let known = self.copies.get(scope, from.into())?;
        if known.is_object() {
            return Some(known);
        }
        if let Ok(map) = v8::Local::<v8::Map>::try_from(from) {
            let to = v8::Map::new(scope);
            self.copies.set(scope, from.into(), to.into())?;
            self.entries(scope, map, to, depth)?;
            return Some(to.into());
        }
        let (from, to) = if let Ok(set) = v8::Local::<v8::Set>::try_from(from) {
            self.spend(scope, set.size())?;
            // Ruby gets a Set as an Array.
            let to = v8::Array::new(scope, 0).into();
            self.copies.set(scope, from.into(), v8::Local::<v8::Object>::into(to))?;
            (set.as_array(scope).into(), to)
        } else {
            let to = if from.is_array() { v8::Array::new(scope, 0).into() } else { v8::Object::new(scope) };
            self.copies.set(scope, from.into(), to.into())?;
            (from, to)
        };
        if !from.is_array() && self.is_error(scope, from) {
            self.error_fields(scope, from, to, depth)?;
        }
        self.properties(scope, from, to, depth)?;
        Some(to.into())
    }

    /// Also true for a function's `prototype = Object.create(Error.prototype)`.
    fn is_error(&self, scope: &v8::PinScope<'s, '_>, mut object: v8::Local<'s, v8::Object>) -> bool {
        if object.is_native_error() {
            return true;
        }
        for _ in 0..MAX_DEPTH {
            let prototype = if object.is_proxy() { None } else { object.get_prototype(scope) };
            if prototype.is_some() && prototype == self.error_prototype {
                return true;
            }
            match prototype.map(v8::Local::<v8::Object>::try_from) {
                Some(Ok(prototype)) => object = prototype,
                _ => return false,
            }
        }
        false
    }

    fn entries(
        &mut self,
        scope: &mut v8::PinScope<'s, '_>,
        from: v8::Local<'s, v8::Map>,
        to: v8::Local<'s, v8::Map>,
        depth: usize,
    ) -> Option<()> {
        self.spend(scope, from.size().saturating_mul(2))?;
        let entries = from.as_array(scope);
        for index in (0..entries.length()).step_by(2) {
            let key = entries.get_index(scope, index)?;
            // JavaScript compares objects by identity. Ruby would hash their contents, which can
            // take forever if the object is large and shares parts of itself.
            if key.is_object() {
                return None;
            }
            let key = self.value(scope, key, depth)?;
            let value = entries.get_index(scope, index + 1)?;
            let value = self.value(scope, value, depth)?;
            to.set(scope, key, value)?;
        }
        Some(())
    }

    /// These are usually not enumerable, and `name` is inherited.
    fn error_fields(
        &mut self,
        scope: &mut v8::PinScope<'s, '_>,
        from: v8::Local<'s, v8::Object>,
        to: v8::Local<'s, v8::Object>,
        depth: usize,
    ) -> Option<()> {
        for name in ["name", "message", "stack", "cause", "errors"] {
            let key = v8::String::new(scope, name)?.into();
            match self.stack.filter(|stack| name == "stack" && depth == 1 && stack.is_string()) {
                Some(stack) => {
                    to.create_data_property(scope, key, stack)?;
                }
                None => {
                    if let Property::Value(value) = read(scope, from, key)?
                        && !value.is_proxy()
                    {
                        let value = self.value(scope, value, depth)?;
                        to.create_data_property(scope, key, value)?;
                    }
                }
            }
        }
        Some(())
    }

    fn properties(
        &mut self,
        scope: &mut v8::PinScope<'s, '_>,
        from: v8::Local<'s, v8::Object>,
        to: v8::Local<'s, v8::Object>,
        depth: usize,
    ) -> Option<()> {
        // Listing the indexes of a huge array could fill the heap.
        if v8::Local::<v8::Array>::try_from(from).is_ok_and(|a| a.length() as usize > self.nodes_left) {
            return None;
        }
        let arguments = v8::GetPropertyNamesArgsBuilder::new()
            .mode(v8::KeyCollectionMode::OwnOnly)
            .property_filter(v8::PropertyFilter::ONLY_ENUMERABLE | v8::PropertyFilter::SKIP_SYMBOLS)
            .key_conversion(v8::KeyConversionMode::ConvertToString)
            .build();
        let keys = from.get_own_property_names(scope, arguments)?;
        self.spend(scope, keys.length() as usize)?;
        for index in 0..keys.length() {
            let key: v8::Local<v8::Name> = keys.get_index(scope, index)?.try_into().ok()?;
            let value = match read(scope, from, key)? {
                Property::Value(value) if !value.is_proxy() => value,
                // Keeps the elements after it in place.
                _ if to.is_array() => v8::undefined(scope).into(),
                _ => continue,
            };
            let value = self.value(scope, value, depth)?;
            to.create_data_property(scope, key, value)?;
        }
        Some(())
    }
}

/// Finds a property like JavaScript does, but stops at anything that could run code.
fn read<'s>(
    scope: &mut v8::PinScope<'s, '_>,
    mut object: v8::Local<'s, v8::Object>,
    key: v8::Local<'s, v8::Name>,
) -> Option<Property<'s>> {
    let value = v8::String::new(scope, "value")?;
    for _ in 0..MAX_DEPTH {
        if object.is_proxy() {
            return Some(Property::Unsafe);
        }
        let descriptor = object.get_own_property_descriptor(scope, key)?;
        if let Ok(descriptor) = v8::Local::<v8::Object>::try_from(descriptor) {
            if !descriptor.has_own_property(scope, value.into())? {
                return Some(Property::Unsafe);
            }
            return Some(Property::Value(descriptor.get(scope, value.into())?));
        }
        match object.get_prototype(scope).map(v8::Local::<v8::Object>::try_from) {
            Some(Ok(prototype)) => object = prototype,
            _ => break,
        }
    }
    Some(Property::Missing)
}
