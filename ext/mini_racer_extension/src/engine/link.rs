//! The mailbox between Ruby threads and the one thread that runs a context's JavaScript.

use std::collections::VecDeque;
use std::sync::{Condvar, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use super::message::{CallbackError, CallbackResult, Event, Failure, Request};

/// Identifies one request, so nested requests cannot take each other's messages.
pub type Ticket = u64;

#[derive(Default)]
struct State {
    requests: VecDeque<(Ticket, Request)>,
    answers: Vec<(Ticket, CallbackResult)>,
    events: Vec<(Ticket, Event)>,
    active: Vec<Ticket>,
    last_ticket: Ticket,
    /// Ruby has given up on this request and any that are nested in it.
    refused: Option<Ticket>,
    owner: Option<Owner>,
    closing: bool,
    closed: bool,
}

struct Owner {
    thread: usize,
    depth: usize,
}

#[derive(Default)]
pub struct Link {
    state: Mutex<State>,
    worker: Condvar,
    ruby: Condvar,
}

pub enum Work {
    Request(Ticket, Request),
    Idle,
    Close,
}

pub enum Reentry {
    Answer(CallbackResult),
    Request(Ticket, Request),
}

#[derive(Debug, PartialEq)]
pub enum Enter {
    Entered,
    Busy,
    Closed,
}

fn take<T>(items: &mut Vec<(Ticket, T)>, ticket: Ticket) -> Option<T> {
    let index = items.iter().position(|(t, _)| *t == ticket)?;
    Some(items.swap_remove(index).1)
}

impl Link {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    // Worker side.

    pub fn next(&self, idle_after: Option<Duration>) -> Work {
        let deadline = idle_after.map(|d| Instant::now() + d);
        let mut state = self.lock();
        loop {
            if let Some((ticket, request)) = state.requests.pop_front() {
                return Work::Request(ticket, request);
            }
            if state.closing && state.active.is_empty() {
                return Work::Close;
            }
            state = match deadline {
                None => self.worker.wait(state).unwrap_or_else(|e| e.into_inner()),
                Some(deadline) => {
                    let now = Instant::now();
                    if now >= deadline {
                        return Work::Idle;
                    }
                    self.worker.wait_timeout(state, deadline - now).unwrap_or_else(|e| e.into_inner()).0
                }
            };
        }
    }

    pub fn emit(&self, ticket: Ticket, event: Event) {
        let mut state = self.lock();
        if matches!(event, Event::Reply(_)) {
            state.active.retain(|t| *t != ticket);
            if state.refused == Some(ticket) {
                state.refused = None;
            }
        }
        state.events.push((ticket, event));
        self.ruby.notify_all();
    }

    pub fn wait_in_callback(&self, ticket: Ticket) -> Reentry {
        let mut state = self.lock();
        loop {
            if state.closing || state.refused.is_some_and(|refused| ticket >= refused) {
                return Reentry::Answer(Err(CallbackError {
                    exception: None,
                    message: b"terminated".to_vec(),
                }));
            }
            if let Some(answer) = take(&mut state.answers, ticket) {
                return Reentry::Answer(answer);
            }
            if let Some((nested, request)) = state.requests.pop_front() {
                return Reentry::Request(nested, request);
            }
            state = self.worker.wait(state).unwrap_or_else(|e| e.into_inner());
        }
    }

    pub fn closed(&self) {
        self.lock().closed = true;
        self.ruby.notify_all();
    }

    // Ruby side.

    /// Takes the context for `thread`, or goes one level deeper if it has it already.
    pub fn enter(&self, thread: usize) -> Enter {
        let mut state = self.lock();
        if state.closing {
            return Enter::Closed;
        }
        match &mut state.owner {
            None => state.owner = Some(Owner { thread, depth: 1 }),
            Some(owner) if owner.thread == thread => owner.depth += 1,
            Some(_) => return Enter::Busy,
        }
        Enter::Entered
    }

    pub fn wait_until_free(&self, stop: &dyn Fn() -> bool) {
        let mut state = self.lock();
        while state.owner.is_some() && !state.closing && !stop() {
            state = self.ruby.wait(state).unwrap_or_else(|e| e.into_inner());
        }
    }

    pub fn leave(&self) {
        let mut state = self.lock();
        if let Some(owner) = &mut state.owner {
            owner.depth -= 1;
            if owner.depth == 0 {
                state.owner = None;
                self.ruby.notify_all();
            }
        }
        if state.closing {
            self.worker.notify_all();
        }
    }

    pub fn owned_by(&self, thread: usize) -> bool {
        self.lock().owner.as_ref().is_some_and(|o| o.thread == thread)
    }

    /// How many requests of the thread that has the context are nested, this one included.
    pub fn depth(&self) -> usize {
        self.lock().owner.as_ref().map_or(1, |owner| owner.depth)
    }

    pub fn submit(&self, request: Request) -> Ticket {
        let mut state = self.lock();
        state.last_ticket += 1;
        let ticket = state.last_ticket;
        if state.closing {
            state.events.push((ticket, Event::Reply(Err(Failure::terminated()))));
            return ticket;
        }
        state.active.push(ticket);
        state.requests.push_back((ticket, request));
        self.worker.notify_all();
        ticket
    }

    pub fn answer(&self, ticket: Ticket, result: CallbackResult) {
        self.lock().answers.push((ticket, result));
        self.worker.notify_all();
    }

    /// Lets a request finish without Ruby: its callbacks fail from now on.
    pub fn refuse(&self, ticket: Ticket) {
        let mut state = self.lock();
        if state.active.contains(&ticket) {
            state.refused = Some(ticket);
            self.worker.notify_all();
        }
    }

    /// False if a different fiber started a request on top of `ticket` and has not finished it.
    pub fn is_innermost(&self, ticket: Ticket) -> bool {
        self.lock().active.last() == Some(&ticket)
    }

    /// Returns `None` once `stop` is true or the deadline has passed.
    pub fn wait_event(
        &self,
        ticket: Ticket,
        deadline: Option<Instant>,
        stop: &dyn Fn() -> bool,
    ) -> Option<Event> {
        let mut state = self.lock();
        loop {
            if let Some(event) = take(&mut state.events, ticket) {
                return Some(event);
            }
            if stop() {
                return None;
            }
            state = match deadline {
                None => self.ruby.wait(state).unwrap_or_else(|e| e.into_inner()),
                Some(deadline) => {
                    let now = Instant::now();
                    if now >= deadline {
                        return None;
                    }
                    self.ruby.wait_timeout(state, deadline - now).unwrap_or_else(|e| e.into_inner()).0
                }
            };
        }
    }

    /// Asks the worker to dispose the isolate. Returns true if a request is still running.
    pub fn close(&self) -> bool {
        let mut state = self.lock();
        state.closing = true;
        // The stop that ends the running request could miss one that has yet to start.
        for (ticket, _) in std::mem::take(&mut state.requests) {
            state.active.retain(|t| *t != ticket);
            state.events.push((ticket, Event::Reply(Err(Failure::terminated()))));
        }
        self.worker.notify_all();
        self.ruby.notify_all();
        !state.active.is_empty()
    }

    pub fn is_closing(&self) -> bool {
        self.lock().closing
    }

    pub fn wait_closed(&self, stop: &dyn Fn() -> bool) -> bool {
        let mut state = self.lock();
        while !state.closed && !stop() {
            state = self.ruby.wait(state).unwrap_or_else(|e| e.into_inner());
        }
        state.closed
    }

    /// Wakes Ruby threads so they look at their `stop` conditions again.
    pub fn wake_ruby(&self) {
        let _state = self.lock();
        self.ruby.notify_all();
    }
}
