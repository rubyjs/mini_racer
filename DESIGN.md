rationale
=========

Before the commit that added this document, Ruby and V8 shared the same system
stack but it's been observed that they don't always co-exist peacefully there.

Symptoms range from unexpected JS stack overflow exceptions and hitting debug
checks in V8, to outright segmentation faults.

To mitigate that, V8 runs on separate threads now.

implementation
==============

Each `MiniRacer::Context` is paired with a native system thread that runs V8.

Multiple Ruby threads can concurrently access the `MiniRacer::Context`.
MiniRacer ensures mutual exclusion. Ruby threads won't trample each other.

The extension is written in Rust on the `v8` crate. `src/engine` runs JavaScript
on the V8 threads and knows nothing about Ruby. The other modules run on Ruby
threads and never touch V8. The two sides exchange owned messages
(`engine/message.rs`) through a mailbox (`engine/link.rs`), so no V8 handle or
Ruby object crosses over.

Values travel in V8's native (de)serialization format. `convert.rs` is an
encoder and decoder for Ruby objects.

Special care has been taken to ensure Ruby and JS functions can call each other
recursively without deadlocking. Each request has a ticket, so nested requests
can't take each other's messages, and a context belongs to one Ruby thread until
its outermost request ends.

Structured clone rejects functions. A marker object takes their place, and Ruby
turns each reference to it into a `MiniRacer::JavaScriptFunction`.

With `capture_error_values: true`, the thrown value is copied in a context that
no script has touched, without running getters or proxy traps. It travels
separately from the message and stack, so a failed copy never replaces the
original exception.

`MiniRacer.pause` closes a gate that every operation using V8 passes, and waits
for the operations that are already through.

V8 in the crate's build doesn't survive a fork by itself. On Linux,
`engine/fork.rs` wraps two libc functions at link time: `madvise`, because V8
otherwise leaves its heap out of the child, and `pthread_create`, because V8's
platform always starts one pool thread.

deliberate changes & known bugs
===============================

- `MiniRacer::Platform.set_flags! :single_threaded` keeps V8 from using
  background threads. Each context still has its own native thread. Pre-fork contexts may be used in the
  child only if the process forks while MiniRacer is quiescent; applications that
  fork from a multi-threaded process should guard all MiniRacer context
  operations and `fork` with the same lock.

- The `Isolate` class is gone. Maintaining a one-to-many relationship between
  isolates and contexts in a multi-threaded environment had a bad cost/benefit
  ratio. `Isolate` methods like `isolate.low_memory_notification` have been
  moved to `Context`, ex., `context.low_memory_notification`.

- The `marshal_stack_depth` argument is still accepted but ignored; it's no
  longer necessary.

- The `timeout` argument no longer interrupts long-running Ruby code. Killing
  or interrupting a Ruby thread executing arbitrary code is fraught with peril.

- Returning an invalid JS `Date` object (think `new Date(NaN)`) now raises a
  `RangeError` instead of silently returning a bogus `Time` object.

- Not all JS objects map 1-to-1 to Ruby objects. Typed arrays and arraybuffers
  are currently mapped to `Encoding::ASCII_8BIT`strings as the closest Ruby
  equivalent to a byte buffer.

- Not all JS objects are serializable/cloneable. Where possible, such objects
  are substituted with a cloneable representation, else a `MiniRacer::RuntimeError`
  is raised.

  Promises, argument objects, map and set iterators, etc., are substituted,
  either with an empty object (promises, argument objects), or by turning them
  into arrays (map/set iterators.)

  Function objects are substituted with a marker so they can be represented
  as `MiniRacer::JavaScriptFunction` objects on the Ruby side.

  SharedArrayBuffers are not cloneable by design but aren't really usable in
  `mini_racer` in the first place (no way to share them between isolates.)
