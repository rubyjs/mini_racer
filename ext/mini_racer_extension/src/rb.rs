//! The Ruby C API calls that Magnus has no safe version of.

use std::ffi::{c_int, c_void};
use std::hint::black_box;
use std::panic::{AssertUnwindSafe, catch_unwind, resume_unwind};
use std::sync::atomic::{AtomicBool, Ordering::SeqCst};

use magnus::rb_sys::{AsRawValue, FromRawValue, protect};
use magnus::value::ReprValue;
use magnus::{Error, Integer, RArray, RString, Value};

use crate::engine::platform;
use crate::gate;

type Outcome<R> = Option<std::thread::Result<R>>;

struct Job<F, R> {
    work: Option<F>,
    outcome: Outcome<R>,
}

struct Waker<'a> {
    interrupted: AtomicBool,
    wake: &'a dyn Fn(),
}

unsafe extern "C" fn run_job<F: FnOnce() -> R, R>(job: *mut c_void) -> *mut c_void {
    // SAFETY: `without_gvl` passes its own `Job`, which outlives this call.
    let job = unsafe { &mut *(job as *mut Job<F, R>) };
    if let Some(work) = job.work.take() {
        job.outcome = Some(catch_unwind(AssertUnwindSafe(work)));
    }
    std::ptr::null_mut()
}

unsafe extern "C" fn wake_up(waker: *mut c_void) {
    // SAFETY: Ruby stops calling this before `without_gvl` returns.
    let waker = unsafe { &*(waker as *const Waker) };
    waker.interrupted.store(true, SeqCst);
    let _ = catch_unwind(AssertUnwindSafe(waker.wake));
}

/// Runs `work` while other Ruby threads can run. `work` must return soon after the flag it gets
/// is set and `wake` has been called. Returns `None` if Ruby has an interrupt to handle first.
pub fn without_gvl<R>(work: impl FnOnce(&dyn Fn() -> bool) -> R, wake: &dyn Fn()) -> Option<R> {
    let waker = Waker { interrupted: AtomicBool::new(false), wake };
    let stop = || waker.interrupted.load(SeqCst);
    let mut job = Job { work: Some(|| work(&stop)), outcome: None };
    release(&mut job, Some(&waker));
    job.outcome.map(|outcome| outcome.unwrap_or_else(|panic| resume_unwind(panic)))
}

/// Like `without_gvl`, but interrupts wait until `work` is done. If one is waiting already, Ruby
/// would raise it instead of releasing the GVL, so `work` then runs with the GVL. It must not
/// need another Ruby thread.
pub fn without_gvl_uninterrupted<R>(work: impl FnOnce() -> R) -> R {
    let mut job = Job { work: Some(work), outcome: None };
    release(&mut job, None);
    let outcome = match (job.outcome, job.work) {
        (Some(outcome), _) => outcome,
        (None, Some(work)) => return work(),
        (None, None) => unreachable!("the job ran without an outcome"),
    };
    outcome.unwrap_or_else(|panic| resume_unwind(panic))
}

fn release<F: FnOnce() -> R, R>(job: &mut Job<F, R>, waker: Option<&Waker>) {
    let (wake, data) = match waker {
        Some(waker) => {
            (Some(wake_up as unsafe extern "C" fn(*mut c_void)), waker as *const Waker as *mut c_void)
        }
        None => (None, std::ptr::null_mut()),
    };
    let flags = rb_sys::RB_NOGVL_INTR_FAIL as c_int;
    // SAFETY: `job` and `waker` outlive the call, and `rb_nogvl` only raises without this flag.
    unsafe {
        rb_sys::rb_nogvl(Some(run_job::<F, R>), job as *mut Job<F, R> as *mut c_void, wake, data, flags);
    }
}

/// Keeps `value` on the stack, where the GC finds it, up to this call.
pub fn keep_alive<T>(value: T) {
    black_box(value);
}

pub fn bytes(string: RString) -> Vec<u8> {
    // SAFETY: copies the bytes before any Ruby code can change the string.
    unsafe { string.as_slice() }.to_vec()
}

/// Calls `read` with the string's bytes. `read` must not run Ruby code.
pub fn with_bytes<R>(string: RString, read: impl FnOnce(&[u8]) -> R) -> R {
    // SAFETY: the callers' closures only copy the bytes.
    let result = read(unsafe { string.as_slice() });
    keep_alive(string);
    result
}

/// `arguments` must be an array that Ruby code cannot reach.
pub fn call(callback: Value, arguments: RArray) -> Result<Value, Error> {
    // SAFETY: nothing can change the array.
    let result = callback.funcall_public("call", unsafe { arguments.as_slice() });
    keep_alive(arguments);
    result
}

pub fn class_name(value: Value) -> String {
    // SAFETY: the name is copied before Ruby code can run.
    unsafe { value.classname() }.into_owned()
}

/// An object that is implemented in C, such as a Proc.
pub fn is_c_data(value: Value) -> bool {
    // SAFETY: `value` is a live object, because Magnus only gives out live ones.
    unsafe { rb_sys::RB_TYPE(value.as_raw()) == rb_sys::ruby_value_type::RUBY_T_DATA }
}

const LITTLE_ENDIAN: c_int = (rb_sys::INTEGER_PACK_LSWORD_FIRST | rb_sys::INTEGER_PACK_LSBYTE_FIRST) as c_int;

/// The sign and the magnitude, or `None` if it needs more than `max_words`.
pub fn unpack_integer(integer: Integer, max_words: usize) -> Option<(bool, Vec<u64>)> {
    // SAFETY: `words` has room for exactly the number of words that is passed.
    unsafe {
        let count = rb_sys::rb_absint_numwords(integer.as_raw(), 64, std::ptr::null_mut());
        if count as usize > max_words {
            return None;
        }
        let mut words = vec![0u64; count as usize];
        let sign =
            rb_sys::rb_integer_pack(integer.as_raw(), words.as_mut_ptr().cast(), count, 8, 0, LITTLE_ENDIAN);
        Some((sign < 0, words))
    }
}

/// `magnitude` is in little-endian order.
pub fn pack_integer(negative: bool, magnitude: &[u8]) -> Result<Integer, Error> {
    let flags = LITTLE_ENDIAN | if negative { rb_sys::INTEGER_PACK_NEGATIVE as c_int } else { 0 };
    // SAFETY: `magnitude` is valid for its length, which is passed.
    let raw = protect(|| unsafe {
        rb_sys::rb_integer_unpack(magnitude.as_ptr().cast(), magnitude.len() as _, 1, 0, flags)
    })?;
    // SAFETY: `rb_integer_unpack` returns an Integer.
    Ok(Integer::from_value(unsafe { Value::from_raw(raw) }).expect("an Integer"))
}

unsafe extern "C" fn at_exit(_: rb_sys::VALUE) {
    let _ = catch_unwind(platform::prepare_exit);
}

extern "C" fn before_fork() {
    let _ = catch_unwind(|| {
        platform::before_fork();
        gate::before_fork();
    });
}

fn after_fork(in_child: bool) {
    let _ = catch_unwind(|| {
        gate::after_fork(in_child);
        platform::after_fork(in_child);
    });
}

extern "C" fn after_fork_in_parent() {
    after_fork(false);
}

extern "C" fn after_fork_in_child() {
    after_fork(true);
}

pub fn install_process_hooks() {
    // SAFETY: the hooks are functions that live as long as the process and catch their panics.
    unsafe {
        rb_sys::rb_set_end_proc(Some(at_exit), rb_sys::Qnil as rb_sys::VALUE);
        libc::pthread_atfork(Some(before_fork), Some(after_fork_in_parent), Some(after_fork_in_child));
    }
}
