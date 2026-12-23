//! The classes that Rust uses. `lib/mini_racer.rb` adds more methods to them.

use std::sync::OnceLock;

use magnus::encoding::Index;
use magnus::rb_sys::AsRawValue;
use magnus::value::{Opaque, ReprValue};
use magnus::{Attr, Error, ExceptionClass, Module, RClass, RModule, Ruby, Value};

use crate::engine::message::Kind;

pub struct Classes {
    pub error: Opaque<ExceptionClass>,
    pub disposed_error: Opaque<ExceptionClass>,
    pub platform_error: Opaque<ExceptionClass>,
    pub pause_timeout_error: Opaque<ExceptionClass>,
    pub fork_error: Opaque<ExceptionClass>,
    pub snapshot_error: Opaque<ExceptionClass>,
    pub parse_error: Opaque<ExceptionClass>,
    pub terminated_error: Opaque<ExceptionClass>,
    pub memory_error: Opaque<ExceptionClass>,
    pub internal_error: Opaque<ExceptionClass>,
    pub runtime_error: Opaque<ExceptionClass>,
    pub script_error: Opaque<ExceptionClass>,
    pub function: Opaque<RClass>,
    pub binary: Opaque<RClass>,
    pub context: Opaque<RClass>,
    pub latin1: Index,
    pub utf16le: Index,
}

static CLASSES: OnceLock<Classes> = OnceLock::new();

/// Constants keep these classes alive. This keeps the GC from moving them.
fn pinned<T: ReprValue>(ruby: &Ruby, value: T) -> Opaque<T> {
    ruby.gc_register_mark_object(value);
    value.into()
}

impl Classes {
    pub fn define(ruby: &Ruby, module: RModule) -> Result<(), Error> {
        let error = |name, parent| Ok::<_, Error>(pinned(ruby, module.define_error(name, parent)?));
        let class = |name| Ok::<_, Error>(pinned(ruby, module.define_class(name, ruby.class_object())?));
        let base = module.define_error("Error", ruby.exception_standard_error())?;
        let eval = module.define_error("EvalError", base)?;
        let script_error = module.define_error("ScriptError", eval)?;
        script_error.define_attr("cause", Attr::Read)?;
        let classes = Classes {
            error: pinned(ruby, base),
            disposed_error: error("ContextDisposedError", base)?,
            platform_error: error("PlatformAlreadyInitialized", base)?,
            pause_timeout_error: error("PauseTimeoutError", base)?,
            fork_error: error("ForkError", base)?,
            snapshot_error: error("SnapshotError", base)?,
            parse_error: error("ParseError", eval)?,
            terminated_error: error("ScriptTerminatedError", eval)?,
            memory_error: error("V8OutOfMemoryError", eval)?,
            internal_error: error("InternalError", eval)?,
            runtime_error: error("RuntimeError", eval)?,
            script_error: pinned(ruby, script_error),
            function: class("JavaScriptFunction")?,
            binary: class("Binary")?,
            context: class("Context")?,
            latin1: ruby.find_encindex("ISO-8859-1")?,
            utf16le: ruby.find_encindex("UTF-16LE")?,
        };
        let _ = CLASSES.set(classes);
        Ok(())
    }

    pub fn get(ruby: &Ruby) -> Result<&'static Self, Error> {
        let missing = || Error::new(ruby.exception_load_error(), "mini_racer is not loaded");
        CLASSES.get().ok_or_else(missing)
    }

    pub fn for_kind(&self, kind: Kind) -> Opaque<ExceptionClass> {
        match kind {
            Kind::Internal => self.internal_error,
            Kind::OutOfMemory => self.memory_error,
            Kind::Parse => self.parse_error,
            Kind::Runtime | Kind::Refused => self.runtime_error,
            Kind::Terminated => self.terminated_error,
        }
    }

    /// Exactly a Date or DateTime, which may not be loaded.
    pub fn is_date(&self, ruby: &Ruby, value: Value) -> bool {
        ["Date", "DateTime"].iter().any(|name| {
            let object = ruby.class_object();
            object.funcall::<_, _, bool>("const_defined?", (*name,)).unwrap_or(false)
                && object
                    .const_get::<_, RClass>(*name)
                    .is_ok_and(|class| class.as_raw() == value.class().as_raw())
        })
    }
}
