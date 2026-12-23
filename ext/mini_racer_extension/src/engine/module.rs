//! ES modules: a single source without imports, whose exports are the result.

use super::isolate::Host;
use super::message::Kind;
use super::script::{Outcome, throw_error};
use super::value::{self, Functions};

pub fn run<'s>(
    host: &Host,
    scope: &mut v8::PinScope<'s, '_>,
    source: v8::Local<'s, v8::String>,
    origin: &v8::ScriptOrigin<'s>,
    kind: &mut Kind,
) -> Option<Outcome<'s>> {
    let mut source = v8::script_compiler::Source::new(source, Some(origin));
    let module = v8::script_compiler::compile_module(scope, &mut source)?;
    *kind = Kind::Refused;
    if let Some(name) = first_import(scope, module) {
        throw_error(scope, &format!("Cannot import '{name}'. Bundle it into this module first"));
        return None;
    }
    // V8 only calls this for imports.
    module.instantiate_module(scope, |_, _, _, _| None)?;
    *kind = Kind::Runtime;
    let promise = host.with_checkpoint(scope, |scope| module.evaluate(scope))?;
    host.settle(scope, promise)?;
    exports(host, scope, module)
}

fn first_import(scope: &v8::PinScope<'_, '_>, module: v8::Local<v8::Module>) -> Option<String> {
    let request = module.get_module_requests().get(scope, 0)?;
    let request = v8::Local::<v8::ModuleRequest>::try_from(request).ok()?;
    Some(request.get_specifier().to_rust_string_lossy(scope))
}

/// Structured clone rejects a module's namespace, so this copies it to a plain object.
fn exports<'s>(
    host: &Host,
    scope: &mut v8::PinScope<'s, '_>,
    module: v8::Local<'s, v8::Module>,
) -> Option<Outcome<'s>> {
    // The module can finish after a stop request, before V8 has acted on it.
    if host.stopping(scope) {
        return None;
    }
    let namespace = module.get_module_namespace().to_object(scope)?;
    let arguments = v8::GetPropertyNamesArgsBuilder::new()
        .mode(v8::KeyCollectionMode::OwnOnly)
        .property_filter(v8::PropertyFilter::SKIP_SYMBOLS)
        .key_conversion(v8::KeyConversionMode::ConvertToString)
        .build();
    let names = namespace.get_own_property_names(scope, arguments)?;
    let mut functions = Functions::default();
    let exports = v8::Object::new(scope);
    for index in 0..names.length() {
        let name: v8::Local<v8::Name> = names.get_index(scope, index)?.try_into().ok()?;
        let value = namespace.get(scope, name.into())?;
        let value = value::simplify(scope, value, &mut functions);
        exports.create_data_property(scope, name, value)?;
    }
    Some(Outcome { value: exports.into(), functions })
}
