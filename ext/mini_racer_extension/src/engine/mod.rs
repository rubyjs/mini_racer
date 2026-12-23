//! Everything that touches V8. Nothing in here knows about Ruby.

mod buffers;
mod callback;
pub mod control;
#[cfg(target_os = "linux")]
mod fork;
mod isolate;
pub mod link;
mod memory;
pub mod message;
mod module;
pub mod platform;
mod rejections;
mod script;
pub mod snapshot;
mod thrown;
mod value;

use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{Arc, Mutex, TryLockError};
use std::time::Duration;

use control::Control;
use isolate::Isolate;
pub use isolate::Options;
use link::{Link, Work};
use message::{Event, Failure, Payload};

/// Bigger than V8's own stack limit of about 1 MB, which counts JavaScript frames only.
const STACK_SIZE: usize = 4 << 20;

/// An isolate and the way to stop it. Survives a fork, unlike the thread that runs it.
#[derive(Default)]
pub struct Engine {
    /// Locked while a request runs.
    isolate: Mutex<Option<Isolate>>,
    pub control: Arc<Control>,
}

impl Engine {
    /// True if a thread that did not survive a fork was running a request.
    pub fn abandoned(&self) -> bool {
        matches!(self.isolate.try_lock(), Err(TryLockError::WouldBlock))
    }

    fn with<T>(&self, run: impl FnOnce(&Isolate) -> T) -> Option<T> {
        self.isolate.lock().unwrap_or_else(|e| e.into_inner()).as_ref().map(run)
    }
}

/// Starts a thread that makes the isolate if there are options for it, and then does what
/// `link` asks. The answer to the first request, 0, says whether the isolate was made.
pub fn start_worker(
    engine: &Arc<Engine>,
    options: Option<Options>,
    idle_gc: Option<Duration>,
) -> std::io::Result<Arc<Link>> {
    let link = Arc::new(Link::default());
    let (engine, worker_link) = (engine.clone(), link.clone());
    std::thread::Builder::new().name("v8-context".into()).stack_size(STACK_SIZE).spawn(move || {
        let link = worker_link;
        if let Some(options) = options {
            let made = catch_unwind(AssertUnwindSafe(|| {
                platform::create(|| Isolate::new(options, engine.control.clone(), link.clone()))
            }));
            let reply = match made {
                Ok(Ok(isolate)) => {
                    *engine.isolate.lock().unwrap_or_else(|e| e.into_inner()) = Some(isolate);
                    Ok(Payload::Nothing)
                }
                Ok(Err(message)) => Err(Failure::internal(message)),
                Err(_) => Err(Failure::internal("internal error")),
            };
            link.emit(0, Event::Reply(reply));
        }
        work(&engine, &link, idle_gc);
    })?;
    Ok(link)
}

fn work(engine: &Engine, link: &Arc<Link>, idle_gc: Option<Duration>) {
    let mut collect = false;
    loop {
        match link.next(idle_gc.filter(|_| collect)) {
            Work::Request(ticket, request) => {
                let reply = catch_unwind(AssertUnwindSafe(|| {
                    engine.with(|isolate| isolate.run(link, ticket, request))
                }));
                let reply = reply.ok().flatten().unwrap_or_else(|| Err(Failure::internal("internal error")));
                collect = true;
                link.emit(ticket, Event::Reply(reply));
            }
            Work::Idle => {
                collect = false;
                let _ = catch_unwind(AssertUnwindSafe(|| {
                    platform::housekeeping(|| {
                        engine.with(|isolate| isolate.collect_garbage(link));
                    })
                }));
            }
            Work::Close => {
                let isolate = engine.isolate.lock().unwrap_or_else(|e| e.into_inner()).take();
                let _ = catch_unwind(AssertUnwindSafe(|| drop(isolate)));
                link.closed();
                return;
            }
        }
    }
}
