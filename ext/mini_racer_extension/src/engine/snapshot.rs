//! Making startup snapshots, and checking loaded ones.

use std::panic::{AssertUnwindSafe, catch_unwind};

use super::memory::Memory;
use super::message::Text;
use super::script::{describe_position, new_string};
use super::{buffers, platform};

pub struct SnapshotError(pub String);

/// Position of the restore function that `guard.js` returns, in the context's snapshot data.
const RESTORE: usize = 0;

/// Position of the context that no snapshot script has run in.
const SAFE_CONTEXT: usize = 0;

/// Makes a context with the original built-ins, whatever the snapshot script did to its own.
pub fn safe_context<'s>(scope: &mut v8::PinScope<'s, '_, ()>) -> v8::Local<'s, v8::Context> {
    v8::Context::from_snapshot(scope, SAFE_CONTEXT, Default::default())
        .unwrap_or_else(|| v8::Context::new(scope, Default::default()))
}

/// Makes a context and puts back what `guard.js` took out of its snapshot.
pub fn new_context<'s>(
    scope: &mut v8::PinScope<'s, '_, ()>,
) -> (v8::Local<'s, v8::Context>, Option<v8::Local<'s, v8::Function>>) {
    let context = v8::Context::new(scope, Default::default());
    let scope = &mut v8::ContextScope::new(scope, context);
    let restore = scope.get_context_data_from_snapshot_once::<v8::Function>(RESTORE).ok();
    if let Some(restore) = restore {
        let undefined = v8::undefined(scope).into();
        restore.call(scope, undefined, &[]);
    }
    (context, restore)
}

/// Runs `work` on a new thread, because a thread can only have one isolate entered.
fn on_thread(
    work: impl FnOnce() -> Result<Vec<u8>, SnapshotError> + Send + 'static,
) -> Result<Vec<u8>, SnapshotError> {
    let thread = std::thread::Builder::new().name("v8-snapshot".into()).stack_size(4 << 20).spawn(work);
    match thread.map(|t| t.join()) {
        Ok(Ok(result)) => result,
        Ok(Err(_)) => Err(SnapshotError("internal error".into())),
        Err(error) => Err(SnapshotError(error.to_string())),
    }
}

pub fn create(code: Text) -> Result<Vec<u8>, SnapshotError> {
    on_thread(move || build(None, &code))
}

pub fn warm_up(blob: Vec<u8>, code: Text) -> Result<Vec<u8>, SnapshotError> {
    on_thread(move || build(Some(blob), &code))
}

fn build(warm_up: Option<Vec<u8>>, code: &Text) -> Result<Vec<u8>, SnapshotError> {
    let warming = warm_up.is_some();
    let made = platform::create(|| {
        platform::start();
        // V8 aborts if the size of a buffer in a snapshot does not fit in 32 bits.
        let memory = Memory::new(0, u32::MAX as usize, Default::default());
        let params =
            v8::CreateParams::default().array_buffer_allocator(buffers::allocator(memory).make_shared());
        let mut isolate = match warm_up.filter(|blob| !blob.is_empty()) {
            Some(blob) => {
                v8::Isolate::snapshot_creator_from_existing_snapshot(blob.into(), None, Some(params))
            }
            None => v8::Isolate::snapshot_creator(None, Some(params)),
        };
        // The crate panics if a creator is dropped without making its blob. After a panic that would
        // abort the process, and the isolate is in no state to make a blob, so this leaks it.
        let Ok(result) = catch_unwind(AssertUnwindSafe(|| fill(&mut isolate, warming, code))) else {
            std::mem::forget(isolate);
            return Err(SnapshotError("internal error".into()));
        };
        if result.is_err() {
            isolate.low_memory_notification();
            v8::scope!(let scope, &mut isolate);
            let context = v8::Context::new(scope, Default::default());
            scope.set_default_context(context);
        }
        Ok((isolate, result))
    });
    let (mut isolate, result) = made?;
    let handling = if warming { v8::FunctionCodeHandling::Keep } else { v8::FunctionCodeHandling::Clear };
    let mut blob = None;
    platform::dispose(platform::address(&mut isolate), || blob = isolate.create_blob(handling));
    result?;
    blob.map(|blob| blob.to_vec()).ok_or_else(|| SnapshotError("failed to create snapshot".into()))
}

/// V8 aborts if a FinalizationRegistry still has callbacks to run when it writes the snapshot.
fn run_finalizers(scope: &mut v8::PinScope<'_, '_>) -> Result<(), SnapshotError> {
    const MAX_COLLECTIONS: usize = 10;
    const MAX_TASKS: usize = 1000;
    const ENDLESS: &str = "Registering garbage from every FinalizationRegistry callback is not supported in \
                           Snapshot.new scripts";
    let tasks = platform::queue_for(platform::address(scope));
    let mut left = MAX_TASKS;
    for _ in 0..MAX_COLLECTIONS {
        scope.low_memory_notification();
        let before = left;
        while let Some(task) = tasks.pop() {
            v8::scope!(let _scope, scope);
            task.run();
            left -= 1;
            if left == 0 {
                return Err(SnapshotError(ENDLESS.into()));
            }
        }
        if left == before {
            return Ok(());
        }
    }
    Err(SnapshotError(ENDLESS.into()))
}

/// Makes V8 forget the current context's waiting FinalizationRegistries, or it aborts when it
/// writes a snapshot. After this nothing keeps the context alive, so none can start to wait.
fn drop_finalizers(scope: &mut v8::PinScope<'_, '_>) {
    scope.clear_kept_objects();
    scope.context_disposed_notification(v8::ContextDependants::NoDependants);
}

fn fill(isolate: &mut v8::OwnedIsolate, warming: bool, code: &Text) -> Result<(), SnapshotError> {
    {
        v8::scope!(let scope, isolate);
        let context = safe_context(scope);
        scope.add_context(context);
    }
    if !warming {
        v8::scope!(let scope, isolate);
        let context = v8::Context::new(scope, Default::default());
        let scope = &mut v8::ContextScope::new(scope, context);
        let finish = run_guard(scope).ok_or(SnapshotError("failed to start snapshot guard".into()))?;
        if let Err(error) = run(scope, "<snapshot>", code).and_then(|()| run_finalizers(scope)) {
            drop_finalizers(scope);
            return Err(error);
        }
        let undefined = v8::undefined(scope).into();
        let outcome = finish
            .call(scope, undefined, &[])
            .ok_or(SnapshotError("failed to finish snapshot guard".into()))?;
        if let Ok(message) = v8::Local::<v8::String>::try_from(outcome) {
            return Err(SnapshotError(message.to_rust_string_lossy(scope)));
        }
        scope.set_default_context(context);
        if let Ok(restore) = v8::Local::<v8::Function>::try_from(outcome) {
            scope.add_context_data(context, restore);
        }
        return Ok(());
    }

    {
        v8::scope!(let scope, isolate);
        let (context, _) = new_context(scope);
        let scope = &mut v8::ContextScope::new(scope, context);
        let ran = run(scope, "<warmup>", code);
        drop_finalizers(scope);
        ran?;
    }
    v8::scope!(let scope, isolate);
    let context = v8::Context::new(scope, Default::default());
    let scope = &mut v8::ContextScope::new(scope, context);
    let restore = scope.get_context_data_from_snapshot_once::<v8::Function>(RESTORE).ok();
    scope.set_default_context(context);
    if let Some(restore) = restore {
        scope.add_context_data(context, restore);
    }
    Ok(())
}

fn run_guard<'s>(scope: &mut v8::PinScope<'s, '_>) -> Option<v8::Local<'s, v8::Function>> {
    let source = v8::String::new(scope, include_str!("../js/guard.js"))?;
    let result = v8::Script::compile(scope, source, None)?.run(scope)?;
    result.try_into().ok()
}

fn run(scope: &mut v8::PinScope<'_, '_>, name: &str, code: &Text) -> Result<(), SnapshotError> {
    v8::scope!(let scope, scope);
    v8::tc_scope!(let scope, scope);
    let ran = (|| {
        let source = new_string(scope, code)?;
        let name = v8::String::new(scope, name)?;
        let origin = super::script::origin(scope, name, false);
        v8::Script::compile(scope, source, Some(&origin))?.run(scope)
    })();
    if ran.is_some() {
        return Ok(());
    }
    let message = scope.message().and_then(|message| {
        let text = message.get(scope).to_rust_string_lossy(scope);
        Some(format!("{text}\n{}", describe_position(scope, message)?))
    });
    Err(SnapshotError(message.unwrap_or_else(|| "unexpected failure".into())))
}

/// Finds damage that would make V8 abort. The offsets follow V8's `SnapshotImpl`, so check them
/// when the crate moves to another V8. This does not make untrusted snapshots safe to load.
pub fn validate(blob: &[u8]) -> Result<(), &'static str> {
    const HEADER: usize = 88;
    const CHECKSUM: usize = 8;
    const READ_ONLY_CHECKSUM: usize = 12;
    const STARTUP_OFFSET: usize = 80;
    const SHARED_HEAP_OFFSET: usize = 84;

    if blob.is_empty() {
        return Ok(());
    }
    if blob.len() > i32::MAX as usize {
        return Err("snapshot is too large");
    }
    if blob.len() < HEADER {
        return Err("snapshot is too short");
    }
    if !v8::StartupData::from(blob.to_vec()).is_valid() {
        return Err("snapshot version mismatch");
    }
    let word = |at: usize| -> usize {
        blob.get(at..at + 4).map_or(0, |b| u32::from_le_bytes([b[0], b[1], b[2], b[3]]) as usize)
    };
    let contexts = word(0);
    if word(4) > 1 {
        return Err("snapshot header is invalid");
    }
    if contexts == 0 {
        return Err("snapshot has no contexts");
    }
    if contexts > (blob.len() - HEADER) / 4 {
        return Err("snapshot context table is invalid");
    }
    let read_only = (HEADER + contexts * 4).next_multiple_of(size_of::<usize>());
    if read_only >= blob.len() {
        return Err("snapshot context table is invalid");
    }
    let (startup, shared_heap) = (word(STARTUP_OFFSET), word(SHARED_HEAP_OFFSET));
    if startup <= read_only || startup >= blob.len() {
        return Err("snapshot read-only section is invalid");
    }
    if shared_heap <= startup || shared_heap >= blob.len() {
        return Err("snapshot startup section is invalid");
    }
    let mut previous = shared_heap;
    for index in 0..contexts {
        let offset = word(HEADER + index * 4);
        if offset <= previous || offset >= blob.len() {
            return Err(if index == 0 && offset <= previous {
                "snapshot shared-heap section is invalid"
            } else {
                "snapshot context section is invalid"
            });
        }
        previous = offset;
    }
    if checksum(&blob[READ_ONLY_CHECKSUM..]) as usize != word(CHECKSUM)
        || checksum(&blob[read_only..startup]) as usize != word(READ_ONLY_CHECKSUM)
    {
        return Err("snapshot checksum mismatch");
    }
    Ok(())
}

/// Fletcher-32, which V8 uses when it is built without zlib.
fn checksum(data: &[u8]) -> u32 {
    let (mut a, mut b) = (0u32, 0u32);
    for chunk in data.chunks(4096) {
        for byte in chunk {
            a += *byte as u32;
            b += a;
        }
        a %= 65535;
        b %= 65535;
    }
    b << 16 | a
}
