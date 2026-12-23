//! mini_racer's Ruby API on V8.
//!
//! `engine` runs JavaScript on worker threads and knows nothing about Ruby. The other modules
//! run on Ruby threads and never touch V8. They exchange owned data through `engine::link`.

mod classes;
mod context;
mod convert;
mod engine;
mod gate;
mod rb;
mod snapshot;

use magnus::r_hash::ForEach;
use magnus::scan_args::scan_args;
use magnus::{Error, Module, Object, RArray, RHash, RString, Ruby, Value, method, prelude::*};

use classes::Classes;
use context::Context;
use engine::platform;
use snapshot::Snapshot;

const MAX_FLAG_LENGTH: usize = 255;

fn set_flag(ruby: &Ruby, name: Value, value: Option<Value>) -> Result<(), Error> {
    let name: RString = name.funcall("to_s", ())?;
    let name = name.to_string()?;
    let mut flag = format!("--{}", name.strip_prefix("--").unwrap_or(&name));
    if let Some(value) = value.filter(|value| !value.is_nil()) {
        let value: RString = value.funcall("to_s", ())?;
        flag = format!("{flag}={}", value.to_string()?);
    }
    if flag.contains('\0') {
        return Err(Error::new(ruby.exception_arg_error(), "flag contains NUL byte"));
    }
    if flag.len() > MAX_FLAG_LENGTH {
        return Err(Error::new(ruby.exception_arg_error(), "flag too long"));
    }
    if platform::add_flag(flag) {
        return Ok(());
    }
    let class = ruby.get_inner(Classes::get(ruby)?.platform_error);
    Err(Error::new(class, "platform already initialized"))
}

fn set_flags(ruby: &Ruby, _class: Value, args: &[Value]) -> Result<(), Error> {
    let args = scan_args::<(), (), RArray, (), RHash, ()>(args)?;
    for flag in args.splat.into_iter() {
        set_flag(ruby, flag, None)?;
    }
    args.keywords.foreach(|name: Value, value: Value| {
        set_flag(ruby, name, Some(value))?;
        Ok(ForEach::Continue)
    })
}

fn single_threaded(_class: Value) -> bool {
    platform::single_threaded()
}

#[magnus::init(name = "mini_racer_extension")]
fn init(ruby: &Ruby) -> Result<(), Error> {
    let module = ruby.define_module("MiniRacer")?;
    Classes::define(ruby, module)?;
    rb::install_process_hooks();
    let version = v8::V8::get_version();
    module.const_set("V8_VERSION", version.strip_suffix("-rusty").unwrap_or(version))?;
    module.const_set("V8_BUILD_ID", concat!("rusty_v8-", "158.1.0"))?;

    module.define_singleton_method("pause", method!(gate::pause, -1))?;

    let pins = module.define_class("Pins", ruby.class_object())?;
    pins.undef_default_alloc_func();
    // Magnus looks the class up on first use, and an interrupt then would make it panic.
    ruby.obj_wrap(convert::Pins::default());
    module.funcall::<_, _, Value>("private_constant", (ruby.to_symbol("Pins"),))?;

    let class = module.define_class("Platform", ruby.class_object())?;
    class.define_singleton_method("set_flags!", method!(set_flags, -1))?;
    class.define_singleton_method("single_threaded?", method!(single_threaded, 0))?;
    class.funcall::<_, _, Value>("private_class_method", (ruby.to_symbol("single_threaded?"),))?;

    let class = module.define_class("Snapshot", ruby.class_object())?;
    class.define_alloc_func::<Snapshot>();
    class.define_method("initialize", method!(Snapshot::initialize, -1))?;
    class.define_method("warmup!", method!(Snapshot::warm_up, 1))?;
    class.define_method("dump", method!(Snapshot::dump, 0))?;
    class.define_method("size", method!(Snapshot::size, 0))?;
    class.define_singleton_method("load", method!(Snapshot::load, 1))?;

    let class = module.define_class("Context", ruby.class_object())?;
    class.define_alloc_func::<Context>();
    class.define_method("initialize", method!(Context::initialize, -1))?;
    class.define_method("eval", method!(Context::eval, -1))?;
    class.define_method("eval_await", method!(Context::eval_await, -1))?;
    class.define_method("call", method!(Context::call, -1))?;
    class.define_method("call_await", method!(Context::call_await, -1))?;
    class.define_method("attach", method!(Context::attach, 2))?;
    class.define_method("stop", method!(Context::stop, 0))?;
    class.define_method("dispose", method!(Context::dispose, 0))?;
    class.define_method("heap_stats", method!(Context::heap_stats, 0))?;
    class.define_method("heap_snapshot", method!(Context::heap_snapshot, 0))?;
    class.define_method("low_memory_notification", method!(Context::low_memory_notification, 0))?;
    class.define_method("perform_microtask_checkpoint", method!(Context::perform_microtask_checkpoint, 0))?;
    class.define_method("pump_message_loop", method!(Context::pump_message_loop, 0))?;
    Ok(())
}
