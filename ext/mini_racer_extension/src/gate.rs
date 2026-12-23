//! `pause`: keeps the other Ruby threads out of V8, so that the process can fork.

use std::cell::RefCell;
use std::sync::{Condvar, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use magnus::rb_sys::AsRawValue;
use magnus::scan_args::{get_kwargs, scan_args};
use magnus::{Error, RHash, Ruby, Thread, Value};

use crate::classes::Classes;
use crate::rb;

struct State {
    /// Each operation's id and thread. An operation can wait for V8 without the GVL.
    operations: Vec<(u64, usize)>,
    pause: Option<Pause>,
    last_id: u64,
}

struct Pause {
    id: u64,
    thread: usize,
    /// False while it still waits for operations to end.
    held: bool,
}

static STATE: Mutex<State> = Mutex::new(State { operations: Vec::new(), pause: None, last_id: 0 });
static CHANGED: Condvar = Condvar::new();

fn lock() -> MutexGuard<'static, State> {
    STATE.lock().unwrap_or_else(|e| e.into_inner())
}

impl State {
    fn new_id(&mut self) -> u64 {
        self.last_id += 1;
        self.last_id
    }

    fn inside(&self, thread: usize) -> bool {
        self.operations.iter().any(|(_, t)| *t == thread)
    }

    /// `ends_others` is for an operation that a waiting pause can depend on.
    fn lets_in(&self, thread: usize, ends_others: bool) -> bool {
        let Some(pause) = &self.pause else { return true };
        // An operation that called back into Ruby has to finish before the pause can start.
        pause.thread == thread || (ends_others && !pause.held) || self.inside(thread)
    }

    fn lets_pause(&self, thread: usize) -> bool {
        self.pause.as_ref().is_none_or(|p| p.thread == thread && self.operations.is_empty())
    }
}

/// Waits without the GVL. It can also return early, so check `ready` again.
fn wait_until(deadline: Option<Instant>, ready: impl Fn(&State) -> bool) {
    let wake = || {
        let _state = lock();
        CHANGED.notify_all();
    };
    let wait = |stop: &dyn Fn() -> bool| {
        let mut state = lock();
        while !ready(&state) && !stop() {
            state = match deadline {
                None => CHANGED.wait(state).unwrap_or_else(|e| e.into_inner()),
                Some(deadline) => {
                    let left = deadline.saturating_duration_since(Instant::now());
                    if left.is_zero() {
                        return;
                    }
                    CHANGED.wait_timeout(state, left).unwrap_or_else(|e| e.into_inner()).0
                }
            };
        }
    };
    rb::without_gvl(wait, &wake);
}

/// Something that a pause has to wait for. Lives on the stack, where it keeps its thread alive.
pub struct Operation {
    id: u64,
    thread: Thread,
}

impl Operation {
    pub fn start(ruby: &Ruby, ends_others: bool) -> Result<Self, Error> {
        let thread = ruby.thread_current();
        let address = thread.as_raw() as usize;
        loop {
            {
                let mut state = lock();
                if state.lets_in(address, ends_others) {
                    let id = state.new_id();
                    state.operations.push((id, address));
                    return Ok(Operation { id, thread });
                }
            }
            wait_until(None, |state| state.lets_in(address, ends_others));
            ruby.thread_check_ints()?;
        }
    }
}

impl Drop for Operation {
    fn drop(&mut self) {
        let mut state = lock();
        state.operations.retain(|(id, _)| *id != self.id);
        if state.pause.is_some() {
            CHANGED.notify_all();
        }
        rb::keep_alive(self.thread);
    }
}

/// Ends the pause with this id, if it got its turn and a fork has not ended it already.
struct Claim(u64);

impl Drop for Claim {
    fn drop(&mut self) {
        let mut state = lock();
        if state.pause.as_ref().is_some_and(|pause| pause.id == self.0) {
            state.pause = None;
            CHANGED.notify_all();
        }
    }
}

pub fn pause(ruby: &Ruby, _module: Value, args: &[Value]) -> Result<Value, Error> {
    let classes = Classes::get(ruby)?;
    if !ruby.block_given() {
        return Err(Error::new(ruby.exception_local_jump_error(), "no block given (yield)"));
    }
    let args = scan_args::<(), (), (), (), RHash, ()>(args)?;
    let args = get_kwargs::<_, (), (Option<Option<f64>>,), ()>(args.keywords, &[], &["timeout"])?;
    let deadline = match args.optional.0.flatten() {
        Some(seconds) if seconds >= 0.0 => {
            // A time too far away to represent is no limit.
            Duration::try_from_secs_f64(seconds).ok().and_then(|limit| Instant::now().checked_add(limit))
        }
        Some(_) => {
            return Err(Error::new(ruby.exception_arg_error(), "timeout must be a non-negative number"));
        }
        None => None,
    };

    let current = ruby.thread_current();
    let thread = current.as_raw() as usize;
    let claim = {
        let mut state = lock();
        if state.inside(thread) {
            let message = "cannot pause from inside a callback from JavaScript";
            return Err(Error::new(ruby.get_inner(classes.runtime_error), message));
        }
        Claim(state.new_id())
    };
    loop {
        {
            let mut state = lock();
            let idle = state.operations.is_empty();
            let pause = state.pause.get_or_insert(Pause { id: claim.0, thread, held: false });
            if pause.thread == thread && idle {
                pause.held = true;
                break;
            }
        }
        if deadline.is_some_and(|deadline| deadline <= Instant::now()) {
            let message = "timed out waiting for other threads to finish with V8";
            return Err(Error::new(ruby.get_inner(classes.pause_timeout_error), message));
        }
        wait_until(deadline, |state| state.lets_pause(thread));
        ruby.thread_check_ints()?;
    }
    let result = ruby.yield_value::<_, Value>(());
    drop(claim);
    rb::keep_alive(current);
    result
}

thread_local! {
    static FORK_GUARD: RefCell<Option<MutexGuard<'static, State>>> = const { RefCell::new(None) };
}

pub fn before_fork() {
    FORK_GUARD.with(|slot| *slot.borrow_mut() = Some(lock()));
}

pub fn after_fork(in_child: bool) {
    let guard = FORK_GUARD.with(|slot| slot.borrow_mut().take());
    if in_child && let Some(mut state) = guard {
        // The threads that were inside are gone.
        state.operations.clear();
        state.pause = None;
    }
}
