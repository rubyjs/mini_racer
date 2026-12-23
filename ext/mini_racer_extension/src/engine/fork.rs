//! Lets V8 survive a fork, which the crate's build of V8 does not support by itself.
//!
//! `build.rs` links this library's calls of two libc functions to the wrappers here.

use std::cell::Cell;
use std::ffi::{c_int, c_void};
use std::ptr::null_mut;

type Entry = extern "C" fn(*mut c_void) -> *mut c_void;

unsafe extern "C" {
    fn __real_madvise(address: *mut c_void, length: usize, advice: c_int) -> c_int;
    fn __real_pthread_create(
        thread: *mut libc::pthread_t,
        attributes: *const libc::pthread_attr_t,
        entry: Entry,
        argument: *mut c_void,
    ) -> c_int;
}

thread_local! {
    static NO_THREADS: Cell<bool> = const { Cell::new(false) };
}

/// While `run` runs, the threads that this thread starts end at once. V8's pool always has a
/// thread. If that waits for work during a fork, V8 aborts in the child when it posts a task.
pub fn without_threads<T>(run: impl FnOnce() -> T) -> T {
    NO_THREADS.set(true);
    let result = run();
    NO_THREADS.set(false);
    result
}

extern "C" fn end_at_once(_: *mut c_void) -> *mut c_void {
    null_mut()
}

/// V8 marks its memory `MADV_DONTFORK`, which would leave a hole in the child.
// SAFETY: only this library links to the name.
#[unsafe(no_mangle)]
unsafe extern "C" fn __wrap_madvise(address: *mut c_void, length: usize, advice: c_int) -> c_int {
    if advice == libc::MADV_DONTFORK {
        return 0;
    }
    // SAFETY: passes on the caller's arguments.
    unsafe { __real_madvise(address, length, advice) }
}

// SAFETY: only this library links to the name.
#[unsafe(no_mangle)]
unsafe extern "C" fn __wrap_pthread_create(
    thread: *mut libc::pthread_t,
    attributes: *const libc::pthread_attr_t,
    entry: Entry,
    argument: *mut c_void,
) -> c_int {
    let entry = if NO_THREADS.get() { end_at_once } else { entry };
    // SAFETY: passes on the caller's arguments, or an entry point that ignores its argument.
    unsafe { __real_pthread_create(thread, attributes, entry, argument) }
}
