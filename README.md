# MiniRacer

[![Test](https://github.com/rubyjs/mini_racer/actions/workflows/ci.yml/badge.svg)](https://github.com/rubyjs/mini_racer/actions/workflows/ci.yml) ![Gem](https://img.shields.io/gem/v/mini_racer)

Minimal, modern embedded V8 for Ruby.

MiniRacer provides a two-way bridge between JavaScript and Ruby. On CRuby,
the native `mini_racer` gem bundles its own build of [upstream V8](https://v8.dev/).
It doesn't need Node.js, `libv8-node`, a system V8, or a compiler. TruffleRuby
uses GraalJS instead.

> [!WARNING]
> **Don't use MiniRacer to run untrusted JavaScript.** It's meant for code you
> trust, such as your own application code and its dependencies. Containing
> malicious scripts isn't part of its threat model: V8 runs inside your Ruby
> process, and `timeout`, `max_memory` and isolated contexts are guards against
> mistakes, not security boundaries. To run scripts written by your users, use
> [QuickRacer](https://github.com/discourse/quick_racer), which runs QuickJS
> inside a Wasmtime sandbox.

We track the V8 branch behind Chrome's
[Extended Stable](https://chromium.googlesource.com/chromium/src/+/HEAD/docs/process/release_cycle.md)
channel, independently of Node.js. It moves to a new V8 version every 8 weeks
and gets fixes in between. See [`v8.lock`](v8.lock) for this checkout's exact
revision, or check `MiniRacer::V8_VERSION` and `MiniRacer::V8_BUILD_ID` in a
running CRuby process.

MiniRacer was created as an alternative to the excellent [therubyracer](https://github.com/cowboyd/therubyracer), which is [no longer maintained](https://github.com/rubyjs/therubyracer/issues/462). Keeping the bridge small makes it easier to upgrade V8 and test the integration.

MiniRacer has an adapter for [execjs](https://github.com/rails/execjs) so it can be used directly with Rails projects to minify assets, run babel or compile CoffeeScript.

## Supported Platforms

The native gem supports CRuby 3.3, 3.4, 4.0 and 4.1 on:

| Platform | Architectures | Minimum version |
| --- | --- | --- |
| Linux (glibc) | x86-64, ARM64 | glibc 2.27 (e.g. RHEL 8, Debian 10, Ubuntu 18.04) |
| Linux (musl) | x86-64, ARM64 | musl 1.2.5 (Alpine 3.20) |
| macOS | Intel, Apple Silicon | macOS 13 |

CI runs the full test suite on the current Debian and Alpine Ruby images, and
on macOS 15 and 26. Older versions down to the minimum should work, but CI
doesn't cover them.

TruffleRuby support on Linux and macOS is experimental (not covered by future API stability promises) and uses GraalJS instead of V8. It requires the TruffleRuby JVM standalone with the GraalVM `js` component (`truffleruby-polyglot-get js`).
JRuby and native Windows (MinGW) are not supported.

### TruffleRuby differences

Compared to CRuby with V8, the experimental TruffleRuby/GraalJS backend has the following differences:

* **Missing methods and constants:** `Context#heap_snapshot` (so `Context#write_heap_snapshot` raises `NoMethodError`), `Context#pump_message_loop`, `Context#perform_microtask_checkpoint`, `MiniRacer.pause` (so `MiniRacer.install_fork_hooks!` raises `NotImplementedError`), `Snapshot.load`, `Snapshot#dump`, `Snapshot#size`, `MiniRacer::V8_VERSION`, `MiniRacer::V8_BUILD_ID`, and `MiniRacer::InternalError` are not defined. `Context#eval_await` and `Context#call_await` raise `MiniRacer::Error`. `Snapshot.new` and `Snapshot#warmup!` replay the snapshot source before the first call instead of capturing a binary heap snapshot.
* **Zeroed `heap_stats`:** `Context#heap_stats` returns a hash with all metrics set to `0`.
* **Unsupported and ignored options:** `raise_on_unhandled_rejection: true`, `capture_error_values: true`, `source_maps: true`, and `verbose_exceptions: true` raise `MiniRacer::Error`. `max_memory:` is accepted for compatibility, not enforced, and logs a warning once per process through `MiniRacer.logger` when set to a non-zero value. `marshal_stack_depth:` is accepted and ignored (as on CRuby). `MiniRacer::Platform.set_flags!` only applies `--use_strict` (`:use_strict`) and ignores other V8 flags.
* **Contexts cannot be reused after `stop` or `timeout:`:** `Context#stop` on an idle context does nothing (and raises `MiniRacer::ContextDisposedError` when disposed), matching CRuby. Once `stop` or `timeout:` terminates a running script, however, `Polyglot::InnerContext#stop` permanently closes the inner context because GraalVM's `TruffleContext` API has no non-closing interrupt; later `eval`, `call`, or `attach` calls raise `MiniRacer::RuntimeError`.
* **Conversion and runtime differences:** JavaScript `Symbol` converts to a Ruby `Symbol` (`:foo`, or `:undefined` for `Symbol()`) rather than a `String` or `nil`; `Map#entries()` returns `[key, value]` pairs instead of a flat array; Ruby `Hash`es with non-object keys convert keys via `to_s` into a plain JavaScript object instead of a `Map`; unmatched UTF-16 surrogates remain UTF-8 rather than `UTF-16LE`; and forking is not supported.

## Supported Ruby Versions & Troubleshooting

MiniRacer only supports non-EOL versions of Ruby. See [Ruby Maintenance Branches](https://www.ruby-lang.org/en/downloads/branches/) for the list of non-EOL Rubies. If you require support for older versions of Ruby install an older version of the gem. Experimental [TruffleRuby](https://github.com/oracle/truffleruby) support is also available (see [TruffleRuby differences](#truffleruby-differences)).

Versions before 0.23.0 use `libv8-node` instead of bundling V8. To try a
prerelease, name it in your Gemfile, e.g. `gem "mini_racer", "~> 0.23.0.pre1"`.

If Bundler selects the `ruby` source gem instead of a native gem:

* Update RubyGems (at least 3.3.22 on Linux) and Bundler (2.5.6 or newer recommended, particularly on Alpine).
* Check `bundle config get force_ruby_platform` and remove that setting unless you want a source build.
* Include deployment platforms in `Gemfile.lock`, e.g. `bundle lock --add-platform x86_64-linux-gnu aarch64-linux-musl`, then `bundle update mini_racer`.
* Once other applications no longer need `libv8-node`, it can be removed like any unused gem. MiniRacer does not remove other gems.

## Upgrading from 0.22

MiniRacer 0.23 replaces `libv8-node` with a bundled build of upstream V8 15.6 on
CRuby and tightens several runtime, option and conversion behaviours.

* **Bundled V8 engine and platforms:** `libv8-node` is no longer a dependency.
  Native gems bundle upstream V8 (Chrome's Extended Stable branch) with
  precompiled adapters for CRuby 3.3, 3.4, 4.0 and 4.1 on six platforms: Linux
  glibc 2.27+ (x86-64, ARM64), Linux musl 1.2.5+ / Alpine 3.20+ (x86-64, ARM64)
  and macOS 13+ (Intel, Apple Silicon). Other platforms and older Ruby versions
  are no longer supported. TruffleRuby remains on GraalJS and is experimental
  (see [TruffleRuby differences](#truffleruby-differences)). Once nothing else
  in your bundle needs `libv8-node`, it can be removed.
* **Source gem installs:** Installing the `ruby` source gem (or a Git
  dependency) on CRuby does not download or build V8 automatically. Set
  `MINI_RACER_DOWNLOAD_ENGINE=1` to opt into a checksum-verified engine
  download, or set `MINI_RACER_ENGINE_DIR` to a trusted local engine directory.
* **Version constants:** `MiniRacer::LIBV8_NODE_VERSION` has been removed. On
  CRuby, use `MiniRacer::V8_VERSION` and `MiniRacer::V8_BUILD_ID` instead.
* **Persisted snapshots:** Rebuild any snapshots saved with `Snapshot#dump`.
  Snapshots from 0.22 are incompatible with V8 15.6 and raise
  `MiniRacer::SnapshotError` in `Snapshot.load`. Key snapshot caches by
  `MiniRacer::V8_BUILD_ID`, platform, V8 flags and script contents.
  `Snapshot.new` also now rejects scripts with `MiniRacer::SnapshotError`
  (instead of aborting) if they use `Intl`, make `globalThis`, `Error`,
  `Iterator` or `Iterator.prototype` non-extensible, define
  `Error.stackTraceLimit` or newer `Iterator` methods as non-configurable, loop
  in `FinalizationRegistry` callbacks, or allocate an `ArrayBuffer` of 4 GiB or
  more.
* **`timeout:` and `max_memory:` scope:** `timeout:` now applies to every
  `Context#attach` call, not only `eval` and `call`, as well as
  `Context#perform_microtask_checkpoint` and `Context#pump_message_loop` on
  CRuby. `max_memory:` applies to those calls too.
* **Idle `Context#stop`:** Calling `Context#stop` when no call is in progress on
  the context is now a no-op instead of terminating the next call. Calls already
  entered from Ruby are still terminated, and `stop` on a disposed context still
  raises `MiniRacer::ContextDisposedError`.
* **Option errors:** Unknown or non-Symbol keyword arguments to `Context.new`,
  `Context#eval` and (on CRuby) `Context#eval_await`, and out-of-range integer
  option values (such as negative values or `1 << 70`), now raise
  `ArgumentError`. Pass `nil` or `0` to leave `timeout:`, `max_memory:`,
  `ensure_gc_after_idle:` or `marshal_stack_depth:` unset.
* **Interrupts in Ruby callbacks:** On CRuby, default `Timeout.timeout`,
  `Interrupt` (Ctrl-C), `SignalException`, `SystemExit`, `Thread#kill`, and
  `throw`/`return` out of an attached callback stop JavaScript immediately and
  cannot be caught by `try`/`catch` or promise handlers. `StandardError`,
  `ScriptError`, `NoMemoryError` and `SystemStackError` stay catchable (so an
  explicit `Timeout.timeout(n, SomeStandardError)` or
  `Thread#raise(StandardError)` remains catchable).
* **Value conversions and `Context#load`:**
  * Typed arrays and `DataView`s that view part of an `ArrayBuffer` now return
    only the view's bytes on CRuby instead of the whole underlying buffer.
  * Ruby `Hash`es with non-object keys (such as floats, integers outside
    `Number.MIN_SAFE_INTEGER..Number.MAX_SAFE_INTEGER`, booleans, `nil`, arrays
    or hashes) now serialize as JavaScript `Map`s on CRuby instead of failing;
    duplicate keys that map to the same JavaScript property name or canonical
    `Map` key collapse with last-write-wins instead of raising
    `MiniRacer::InternalError`.
  * Ruby `Date` values (including nested values and callback return values) and
    `Time` subclasses now convert to JavaScript `Date` objects on CRuby (via
    `to_time` for `Date`, representing midnight in Ruby's local timezone)
    instead of `"Undefined Conversion"`, and return to Ruby as `Time` when
    passed back from JavaScript. `Date` and `DateTime` also work when
    `require "date"` runs after context creation.
  * Arbitrary Ruby string encodings (such as `Shift_JIS` and `UTF-16BE`) are
    supported on CRuby, and odd-length `UTF-16LE` strings now raise
    `MiniRacer::RuntimeError` instead of being truncated.
  * `Context#load` now discards the script's completion value and returns `nil`
    instead of converting the last expression.
* **Immediate `Context#dispose`:** On CRuby, `Context#dispose` now frees V8's
  memory, stops its native thread and releases attached Ruby callbacks before
  returning, instead of waiting for Ruby's garbage collector.
* **`V8OutOfMemoryError` and `max_memory:` limits:** On CRuby, reaching V8's
  heap limit now raises `MiniRacer::V8OutOfMemoryError` (or
  `MiniRacer::SnapshotError` in `Snapshot.new` and `Snapshot#warmup!`) instead
  of aborting the process. `max_memory:` also counts external buffers
  (`ArrayBuffer`, `TypedArray`, fixed `SharedArrayBuffer` and
  `WebAssembly.Memory`), enforces single large heap allocations, and raises V8's
  old-generation limit up to 3 GiB when set above 1 GiB. It remains a soft
  limit: a single `ArrayBuffer`, `TypedArray` or `SharedArrayBuffer` larger than
  `max_memory:` throws a JavaScript `RangeError` (`MiniRacer::RuntimeError`),
  growable `SharedArrayBuffer`s are not tracked cumulatively, and V8's
  near-heap-limit recovery is bounded (four headroom bumps), so a script that
  keeps allocating after repeated rescued `V8OutOfMemoryError`s can still abort
  the process — dispose such a context instead of reusing it.
* **Forking (`MiniRacer::ForkError`):** On CRuby, using a context or snapshot in
  a forked child after the parent initialized V8's default platform now raises
  `MiniRacer::ForkError` instead of crashing or hanging. A `:single_threaded`
  context that was in use during a fork raises `MiniRacer::ForkError` too
  (previously `MiniRacer::RuntimeError` or a hang). Pre-fork applications that
  use MiniRacer in both parent and child should call
  `MiniRacer::Platform.set_flags!(:single_threaded)` and
  `MiniRacer.install_fork_hooks!` (or `MiniRacer.pause`) before creating any
  context or snapshot (see [Fork Safety](#fork-safety)).
* **Hot numeric loops:** MiniRacer disables V8's `--turboshaft-loop-unrolling`
  by default on CRuby so allocating loops cannot ignore `timeout:`,
  `Context#stop` or `max_memory:` (a small ~4–10% difference on tight numeric
  loops; `:turboshaft_loop_unrolling` re-enables it at the cost of that V8 bug).
  Separately, because the bundled V8 enables pointer compression (cutting V8
  heap memory roughly in half compared to `libv8-node`, but using 31-bit signed
  Smis instead of 32-bit), hot loops whose 32-bit `| 0` integer accumulator
  exceeds `2**30 - 1` (`1,073,741,823`) across an on-stack-replacement (OSR)
  entry or an untyped function parameter box to a `HeapNumber` and fall back to
  `Float64` addition and `Int32` truncation per iteration in V8's TurboFan
  (about 10× slower on a 100M-iteration integer sum). To avoid that fallback,
  keep the accumulator in a local variable initialized to `0` inside the inner
  loop or a helper function, or coerce an integer parameter with `s |= 0` at the
  start of a reusable function. `MiniRacer::Platform.set_flags!(:turbolev)` also
  avoids the OSR fallback, but enables V8's non-default Turbolev tier and slowed
  down some repeatedly called functions in our benchmarks, so measure your own
  workload first.

## Features

### Simple eval for JavaScript

You can simply eval one or many JavaScript snippets in a shared context

```ruby
context = MiniRacer::Context.new
context.eval("var adder = (a,b)=>a+b;")
puts context.eval("adder(20,22)")
# => 42
```

`Context#load(path)` executes a JavaScript file and returns `nil`. Unlike `eval`,
it discards the script's final value, so loading a file does not invoke getters
while converting that value to Ruby. Script errors still propagate normally.

### Browser and Node.js APIs

A context has the JavaScript language, but not the APIs that browsers and
Node.js add, such as `window`, the DOM, `fetch`, `process`, `require` and
`setTimeout`. On CRuby, `console` exists but prints nothing. Attach or define
what your code needs:

```ruby
context = MiniRacer::Context.new
context.attach("console.log", proc { |*args| puts args.join(" ") })
context.eval("console.log('hello', 42)")
# prints "hello 42"
```

On CRuby you can build timers on `Atomics.waitAsync`.
[`eval_await` and `call_await`](#promises-call_await-and-eval_await) run them
while they wait:

```ruby
context = MiniRacer::Context.new
context.eval(<<~JS)
  {
    const pending = new Set();
    let lastId = 0;
    globalThis.setTimeout = (callback, ms = 0, ...args) => {
      const id = ++lastId;
      const cell = new Int32Array(new SharedArrayBuffer(4));
      pending.add(id);
      Atomics.waitAsync(cell, 0, 0, Math.max(ms, 1)).value.then(() => {
        if (pending.delete(id)) callback(...args);
      });
      return id;
    };
    globalThis.clearTimeout = (id) => { pending.delete(id); };
  }
JS
context.eval_await("new Promise((resolve) => setTimeout(resolve, 100, 'done'))")
# => "done" after 100 ms
```

After a plain `eval` or `call`, nothing runs the timers until you do. To run
those that are due, use `nil while context.pump_message_loop`. Catch errors
inside the callback or enable [unhandled promise rejection reporting](#unhandled-promise-rejections).

### Modules and npm packages

`eval` and `load` run plain scripts. `import` and `export` raise
`MiniRacer::ParseError`, and there is no `require`. Bundle modules into one
script that sets a global first, for example with
[esbuild](https://esbuild.github.io):

```sh
esbuild src/index.js --bundle --format=iife --global-name=MyLib --outfile=my_lib.js
```

```ruby
context = MiniRacer::Context.new
context.load("my_lib.js")
context.call("MyLib.greet", "Ada") # greet is exported by src/index.js
# => "Hello, Ada!"
```

With webpack, set `output.library`, `output.libraryTarget` and
`output.globalObject` as in
[this example](examples/source-map-support/webpack.config.js).

Some bundles expect a browser and fail while loading. If `window` is all they
need, run `context.eval("globalThis.window = globalThis")` first. Code that
needs a DOM won't work, so use the package's server-side build if it has one.

On CRuby, `eval_await` can also run a single file as a module. The file can use
`await` at the top level, and you get back what it exports:

```ruby
context = MiniRacer::Context.new
context.eval_await(<<~JS, filename: "answer.mjs", module: true)
  export const answer = await Promise.resolve(42);
  globalThis.double = (x) => x * 2;
JS
# => {"answer" => 42}
context.call("double", 21)
# => 42
```

Nothing in a module is global by default, so assign the functions that you want
to `call` to `globalThis`. In the result, exported functions are only
[placeholders](#functions-and-symbols). Imports raise `MiniRacer::RuntimeError`.
Bundle them into the file first, with `--format=esm` if you use esbuild.

### Attach global Ruby functions to your JavaScript context

You can attach one or many ruby proc that can be accessed via JavaScript

```ruby
context = MiniRacer::Context.new
context.attach("math.adder", proc{|a,b| a+b})
puts context.eval("math.adder(20,22)")
# => 42
```

```ruby
context = MiniRacer::Context.new
context.attach("array_and_hash", proc{{a: 1, b: [1, {a: 1}]}})
puts context.eval("array_and_hash()")
# => {"a" => 1, "b" => [1, {"a" => 1}]}
```

A dotted name such as `math.adder` creates the objects it needs. Ruby receives
the JavaScript arguments, but not `this`. Use a `proc` if callers may leave out
arguments or add extra ones, as JavaScript allows. A lambda or method raises
`ArgumentError` instead.

On CRuby, `StandardError`, `ScriptError`, `NoMemoryError` and `SystemStackError`
raised by a callback can be caught by JavaScript, and propagate back to Ruby if
uncaught. Interrupts such as default `Timeout.timeout`, `Interrupt` (Ctrl-C),
`SignalException` and `SystemExit` stop JavaScript immediately and cannot be
caught by `try`/`catch` or promise handlers. An explicit
`Timeout.timeout(n, SomeStandardError)` or `Thread#raise(StandardError)` cannot
be distinguished from the callback's own errors and stays catchable by
JavaScript.

### Converting values between Ruby and JavaScript

Values are copied, so changing one side doesn't affect the other. On CRuby:

| Ruby | JavaScript |
| --- | --- |
| `nil` | `null` |
| `true`, `false` | boolean |
| `Integer` | number, or `BigInt` beyond `Number.MAX_SAFE_INTEGER` |
| `Float` | number |
| `String`, `Symbol` | string |
| `Array` | `Array` |
| `Hash` with string, symbol or safe integer keys | object |
| `Hash` with other keys | `Map` |
| `Time`, `DateTime`, `Date` | `Date` |
| [`MiniRacer::Binary`](#return-binary-data-from-ruby-to-javascript) | `Uint8Array` |

| JavaScript | Ruby |
| --- | --- |
| `null`, `undefined` | `nil` |
| boolean | `true`, `false` |
| number | `Integer` if whole, otherwise `Float` |
| `BigInt` | `Integer` |
| string | `String` |
| `Array`, `Set` | `Array` |
| `Map` | `Hash` |
| other objects | `Hash` with string keys |
| `Date` | `Time` |
| `RegExp` | its source as a `String` |
| `ArrayBuffer`, typed arrays, `DataView` | binary `String` (view bytes only) |
| `Error` | `MiniRacer::ScriptError` |
| [function](#functions-and-symbols) | `MiniRacer::JavaScriptFunction`, a placeholder |
| [`Symbol`](#functions-and-symbols) | its description as a `String` |

A `Map` compares object keys by value in Ruby, but becomes a `Hash` that
compares by identity if that would take too long or if several keys contain
themselves.

Convert other Ruby objects yourself first. Most raise an error, but a few, such
as `BigDecimal`, `Set` and `Proc`, arrive as the string
`"Undefined Conversion"`.

Ruby `Date` and `DateTime` values, including those nested in arrays or hashes,
are converted to JavaScript `Date` objects via `to_time`. A date-only `Date`
therefore represents midnight in Ruby's local timezone. `DateTime` keeps its
existing conversion, preserving its time of day and the instant defined by its
offset. JavaScript dates are returned to Ruby as `Time` values.

Ruby `Integer` and JavaScript `BigInt` values are converted exactly up to a
16 MiB magnitude (about 134 million bits). Larger individual values are
rejected with a serialization error rather than truncated.

#### Functions and symbols

JavaScript functions can't be passed to Ruby. A `MiniRacer::JavaScriptFunction`
only marks that there was one: you can't call it or pass it back. Keep the
function in JavaScript and give Ruby an id for it:

```ruby
context = MiniRacer::Context.new
context.eval(<<~JS)
  const callbacks = new Map();
  let lastId = 0;
  function register(callback) {
    callbacks.set(++lastId, callback);
    return lastId;
  }
  function invoke(id, ...args) {
    return callbacks.get(id)(...args);
  }
JS
context.attach("withPrice", proc { |id| context.call("invoke", id, 20) })
context.eval("withPrice(register((price) => price * 2))")
# => 40
```

JavaScript symbols don't survive a round trip either. Ruby gets the description,
and passing it back gives JavaScript a string.

Don't put functions or symbols inside arrays or objects that you pass to Ruby.
Depending on where they are, they are dropped, raise an error, or turn the whole
result into `{"error" => "..."}`.

### Return binary data from Ruby to JavaScript

Attached Ruby functions can return binary data as `Uint8Array` using `MiniRacer::Binary`:

```ruby
require "digest"

context = MiniRacer::Context.new
context.attach("sha256_raw", ->(data) {
  MiniRacer::Binary.new(Digest::SHA256.digest(data))
})

# Inside JavaScript the return value is a Uint8Array
context.eval("sha256_raw('hello') instanceof Uint8Array") # => true
context.eval("sha256_raw('hello').length")                 # => 32
```

This is useful when you need to pass raw bytes (e.g., cryptographic digests, compressed data, binary file contents) from Ruby to JavaScript. The `MiniRacer::Binary` wrapper tells the bridge to serialize the data as a `Uint8Array` on the JavaScript side rather than a string.

### GIL free JavaScript execution

The Ruby Global interpreter lock is released when scripts are executing:

```ruby
context = MiniRacer::Context.new
Thread.new do
  sleep 1
  context.stop
end
context.eval("while(true){}")
# => MiniRacer::ScriptTerminatedError is raised
```

This allows you to execute multiple scripts in parallel.

`Context#stop` terminates a call that is currently in progress on the context (including nested calls inside Ruby callbacks) and does nothing if the context is idle. A late watchdog thread like the one above will therefore not affect a later unrelated call if the script finishes first. If another thread is waiting to use the context, `stop` applies only to the call currently owning it. On a disposed context, `stop` still raises `MiniRacer::ContextDisposedError`.

### Timeout Support

Contexts can specify a default timeout for scripts (in milliseconds):

```ruby
context = MiniRacer::Context.new(timeout: 1000)
context.eval("while(true){}")
# => exception is raised after 1 second (1000 ms)
```

`timeout:` applies to `eval`, `call`, `load` and every `attach` call, and on CRuby also to `eval_await`, `call_await`, `perform_microtask_checkpoint` and `pump_message_loop`.

Pass `nil` or `0` (or omit the option) to leave `timeout:`, `max_memory:`, `ensure_gc_after_idle:` or `marshal_stack_depth:` unset. Unknown keyword arguments to `Context.new`, `eval` and (on CRuby) `eval_await`, and out-of-range integer option values, raise `ArgumentError`.

### Memory softlimit Support

Contexts can specify a memory softlimit for scripts

```ruby
# terminates script if heap usage exceeds 200mb after V8 garbage collection has run
context = MiniRacer::Context.new(max_memory: 200_000_000)
context.eval("var a = new Array(10000); while(true) {a = a.concat(new Array(10000)) }")
# => V8OutOfMemoryError is raised
```

On CRuby, `max_memory` also counts external memory for fixed and resizable `ArrayBuffer`, `TypedArray`, fixed `SharedArrayBuffer`, and both shared and non-shared `WebAssembly.Memory`. A single `ArrayBuffer`, `TypedArray`, or `SharedArrayBuffer` allocation larger than `max_memory` fails with a JavaScript `RangeError` (`MiniRacer::RuntimeError`). Oversized `WebAssembly.Memory` allocations and cumulative or combined heap-plus-external overflows raise `MiniRacer::V8OutOfMemoryError`, including when JavaScript catches the allocation `RangeError` and continues.

This is a soft limit. V8 may round the size of a grown WebAssembly memory up to the next power of two. Overlapping counters mean that mixing fixed `SharedArrayBuffer` and resizable `ArrayBuffer` can use up to roughly twice the limit. Growable `SharedArrayBuffer` allocations are not tracked cumulatively. A script that keeps allocating after repeated rescued `MiniRacer::V8OutOfMemoryError`s can still exhaust V8's heap limit and abort the process; dispose such a context instead of reusing it.

### Logging

MiniRacer sends its own warnings, such as deep recursion between Ruby and
JavaScript, to `Kernel.warn` by default. To redirect them for all contexts,
set `MiniRacer.logger` to any object that responds to `warn(message)`:

```ruby
MiniRacer.logger = Rails.logger  # Use your application's logger
MiniRacer.logger = nil           # Silence MiniRacer warnings
MiniRacer.logger = Kernel        # Restore the default (current $stderr)
```

If a custom logger raises `StandardError`, MiniRacer falls back to `Kernel.warn`.
This setting doesn't affect JavaScript exceptions, `console.log`, or V8's own output.

### Rich Debugging with File Name in Stack Trace Support

You can provide `filename:` to `#eval` which will be used in stack traces produced by V8:

```ruby
context = MiniRacer::Context.new
context.eval("var foo = function() {bar();}", filename: "a/foo.js")
context.eval("bar()", filename: "a/bar.js")

# JavaScript at a/bar.js:1:1: ReferenceError: bar is not defined (MiniRacer::RuntimeError)
# …
```

### Capturing JavaScript error values

On CRuby, pass `capture_error_values: true` to `Context.new` to keep a Ruby
copy of the value JavaScript threw. This lets you read custom error fields
without wrapping your script in `try`/`catch` or shifting its line numbers:

```ruby
context = MiniRacer::Context.new(capture_error_values: true)
begin
  context.eval(<<~JS, filename: "form.js")
    const error = new TypeError("Invalid email");
    error.details = { field: "email" };
    throw error;
  JS
rescue MiniRacer::RuntimeError => e
  e.message                             # => "TypeError: Invalid email"
  e.backtrace.first                     # => "JavaScript at form.js:1:15"
  e.error_value_captured?               # => true
  e.error_value.dig("details", "field") # => "email"
end
```

This applies to `eval`, `call`, `load`, and to exceptions and promise
rejections in `eval_await` and `call_await`. The copy is independent of the
context and still works after `dispose`.

A thrown `Error` becomes a hash with string keys. It includes `name`,
`message`, `stack`, `cause` and `errors` when available, plus its own
enumerable data properties. Nested errors are hashes too. Capture skips
getters, symbol keys and proxy properties. It reuses the stack already
formatted for the exception rather than formatting nested stacks. Returning
an `Error` instead of throwing it still gives you a `MiniRacer::ScriptError`.

JavaScript can also throw other values: `throw 42` gives you `42`, and
`throw null` or `throw undefined` gives you `nil` with `error_value_captured?`
true. Both readers are available on `MiniRacer::EvalError`.

Capture is off by default and is best effort. Large or deeply nested values,
`Map` objects with object keys, and values such as `SharedArrayBuffer` can't
be copied. If nothing was captured, `error_value` is `nil` and
`error_value_captured?` is false. A failed copy doesn't replace the original
exception. Enabling capture on TruffleRuby raises `MiniRacer::Error`.

### Fork Safety

Some Ruby web servers employ forking (for example unicorn or puma in clustered mode). V8 is not fork safe by default and sadly Ruby does not have support for fork notifications per [#5446](https://bugs.ruby-lang.org/issues/5446).

If a process uses MiniRacer before it forks, and its children use MiniRacer too, do this before creating any `MiniRacer::Context` or `MiniRacer::Snapshot`, for example in a Rails initializer:

```ruby
MiniRacer::Platform.set_flags!(:single_threaded)
MiniRacer.install_fork_hooks!
```

`:single_threaded` is required because V8's default platform has worker threads, which don't exist in a forked child. If a process used the default platform, contexts and snapshots raise `MiniRacer::ForkError` in its children. The default platform is fine if V8 is only used after the fork, or never in the child.

`install_fork_hooks!` makes `fork` wait until no other thread is using MiniRacer. Without it, a child can hang, or get a `MiniRacer::ForkError` for a context that was in use. If the other threads take longer than `timeout:` seconds (5 by default, `nil` for no limit), `fork` raises `MiniRacer::PauseTimeoutError`. It also raises an error inside a Ruby callback from JavaScript. The hooks cover `Kernel#fork`, `Process.fork` and `IO.popen("-")`, but not `Process.daemon` or C extensions that fork.

You can also do this yourself. Other threads can't run JavaScript or dispose contexts while the block runs:

```ruby
pid = MiniRacer.pause(timeout: 5) { fork { do_work } }
```

If you want to ensure your application does not leak memory after fork either:

1. Ensure no `MiniRacer::Context` objects are created in the master process; or
2. Dispose manually of all `MiniRacer::Context` objects prior to forking

```ruby
# before fork

require "objspace"
ObjectSpace.each_object(MiniRacer::Context){|c| c.dispose}

# fork here
```

### Threadsafe

Context usage is threadsafe

```ruby
context = MiniRacer::Context.new
context.eval("counter=0; plus=()=>counter++;")

(1..10).map do
  Thread.new {
    context.eval("plus()")
  }
end.each(&:join)

puts context.eval("counter")
# => 10
```

A Ruby callback can switch fibers (for example via `Enumerator#next`), and the same thread can keep using the context meanwhile. Other threads wait until the suspended call or its thread has ended, or Ruby has garbage collected its fiber. A context keeps its callbacks alive, and with them everything they refer to, which often includes the enumerator itself. So call `rewind` on an enumerator that you don't read to its end. If a nested call is still in progress when the callback it was made from returns, it ends and raises `MiniRacer::RuntimeError` when resumed. A signal handler that uses a context while its JavaScript is running gets a `MiniRacer::RuntimeError`.

### Snapshots

Contexts can be created with pre-loaded snapshots:

```ruby
snapshot = MiniRacer::Snapshot.new("function hello() { return 'world!'; }")

context = MiniRacer::Context.new(snapshot: snapshot)

context.eval("hello()")
# => "world!"
```

Snapshots can come in handy for example if you want your contexts to be pre-loaded for efficiency. It uses [V8 snapshots](http://v8project.blogspot.com/2015/09/custom-startup-snapshots.html) under the hood; see [this link](http://v8project.blogspot.com/2015/09/custom-startup-snapshots.html) for caveats using these, in particular:

> There is an important limitation to snapshots: they can only capture V8’s
> heap. Any interaction from V8 with the outside is off-limits when creating the
> snapshot. Such interactions include:
>
> * defining and calling API callbacks (i.e. functions created via v8::FunctionTemplate)
> * creating typed arrays, since the backing store may be allocated outside of V8
>
> And of course, values derived from sources such as `Math.random` or `Date.now`
> are fixed once the snapshot has been captured. They are no longer really random
> nor reflect the current time.

Snapshot scripts passed to `Snapshot.new` that read or write `Intl` are
rejected with `MiniRacer::SnapshotError`: V8 cannot serialize Intl's foreign
handles, and allowing them to reach snapshot creation aborts the process.
`Snapshot#warmup!` may use Intl because its temporary context is discarded
before the snapshot is created.

V8 adds some built-ins, such as `WebAssembly` and `Error.stackTraceLimit`, each
time it creates a context from a snapshot, and aborts the process if it can't.
`Snapshot.new` therefore also rejects scripts that:

* make `globalThis`, `Error`, `Iterator` or `Iterator.prototype` non-extensible,
  for example with `Object.freeze`. Freeze them in each context instead.
* define `Error.stackTraceLimit`, `Iterator.concat`, `Iterator.zip`,
  `Iterator.zipKeyed`, `Iterator.prototype.join` or `Iterator.prototype.includes`
  as non-configurable, which is the default for `Object.defineProperty`. Pass
  `configurable: true`, or assign them normally.

V8 also can't store pending `FinalizationRegistry` callbacks, so `Snapshot.new`
runs them after the script. It rejects scripts whose callbacks keep registering
objects that are already garbage. An `ArrayBuffer` with a size or `maxByteLength`
of 4 GiB or more throws a `RangeError` in the script.

Also note that snapshots can be warmed up, using the `warmup!` method, which allows you to call functions which are otherwise lazily compiled to get them to compile right away; any side effect of your warm up code being then dismissed. [More details on warming up here](https://github.com/electron/electron/issues/169#issuecomment-76783481), and a small example:

```ruby
snapshot = MiniRacer::Snapshot.new("var counter = 0; function hello() { counter++; return 'world! '; }")

snapshot.warmup!("hello()")

context = MiniRacer::Context.new(snapshot: snapshot)

context.eval("hello()")
# => "world! 1"
context.eval("counter")
# => 1
```

Snapshots can also be persisted to disk for faster startup:

```ruby
# Save a snapshot to disk
snapshot = MiniRacer::Snapshot.new('var foo = "bar";')
File.binwrite("snapshot.bin", snapshot.dump)

# Load it back in a later process
blob = File.binread("snapshot.bin")
snapshot = MiniRacer::Snapshot.load(blob)
context = MiniRacer::Context.new(snapshot: snapshot)
context.eval("foo")
# => "bar"
```

Key snapshot caches by `MiniRacer::V8_BUILD_ID`, platform, V8 flags and script contents. Regenerate them on upgrade. Snapshots are architecture and V8-version specific. A snapshot created on one platform (e.g., ARM64 macOS) cannot be loaded on a different platform (e.g., x86_64 Linux). Snapshots are best used for same-machine caching or homogeneous deployment environments.

**Security note:** Only load snapshots from trusted sources. V8 snapshots are not designed to be safely loaded from untrusted input—malformed or malicious snapshot data may cause crashes or memory corruption. `Snapshot.load` performs basic version, header, section-offset, and checksum validation, but this is not a sandbox.

### Garbage collection

You can make the garbage collector more aggressive by defining the context with `MiniRacer::Context.new(ensure_gc_after_idle: 1000)`. Using this will ensure V8 will run a full GC using `context.low_memory_notification` 1 second after the last eval on the context. Low memory notifications ensure long living contexts use minimal amounts of memory.

### V8 Runtime flags

On CRuby, set process-wide V8 flags **before** creating the first context or
snapshot. Changing flags after initialization raises
`MiniRacer::PlatformAlreadyInitialized`.

```ruby
require "mini_racer"
MiniRacer::Platform.set_flags!(:expose_gc, max_old_space_size: 256)
context = MiniRacer::Context.new
context.eval("gc()")
```

`:expose_gc` makes `gc()` available to JavaScript. `:max_old_space_size` limits
V8's old generation in MiB, not the whole process. For pre-fork servers, see
[the `:single_threaded` guidance](#fork-safety).

Flags change between V8 releases. To list the flags supported by the actual
engine in your bundle, run this in a **separate process** (`--help` exits):

```sh
bundle exec ruby -rmini_racer -e 'MiniRacer::Platform.set_flags!(:help); MiniRacer::Context.new'
```

## Controlling memory

When hosting v8 you may want to keep track of memory usage, use `#heap_stats` to get memory usage:

```ruby
context = MiniRacer::Context.new
# use context
p context.heap_stats
# {:total_physical_size=>1280640,
#  :total_heap_size_executable=>4194304,
#  :total_heap_size=>3100672,
#  :used_heap_size=>1205376,
#  :heap_size_limit=>1501560832}
```

If you wish to dispose of a context before waiting on the GC use `#dispose`:

```ruby
context = MiniRacer::Context.new
context.eval("let a='testing';")
context.dispose
context.eval("a = 2")
# MiniRacer::ContextDisposedError

# nothing works on the context from now on, it's a shell waiting to be disposed
```

A MiniRacer context can also be dumped in a heapsnapshot file using `#write_heap_snapshot(file_or_io)`

```ruby
context = MiniRacer::Context.new
# use context
context.write_heap_snapshot("test.heapsnapshot")
```

This file can then be loaded in the "memory" tab of the [Chrome DevTools](https://developer.chrome.com/docs/devtools/memory-problems/heap-snapshots/#view_snapshots).

### Function call

This calls the function passed as first argument:

```ruby
context = MiniRacer::Context.new
context.eval("function hello(name) { return `Hello, ${name}!` }")
context.call("hello", "George")
# "Hello, George!"
```

`call` looks the name up on the global object, so dotted paths such as
`math.add` work too. Functions declared with `let`, `const` or `class` aren't on
the global object, and `call` can't find them.

Performance is slightly better than running `context.eval("hello('George')")` since:

* compilation of eval'd string is avoided
* function arguments don't need to be converted to JSON

### Promises: call_await and eval_await

`call_await` and `eval_await` work like `call` and `eval`, but when the result is a
Promise they block until it settles and return the settled value. A rejected
promise raises `MiniRacer::RuntimeError`, just like a synchronous `throw`:

```ruby
context = MiniRacer::Context.new
context.eval("async function f(x) { await Promise.resolve(); return x * 2 }")
context.call_await("f", 21)
# => 42

context.eval_await("(async () => 6 * 7)()")
# => 42

context.eval("async function boom() { throw new Error('kaboom') }")
context.call_await("boom")
# => raises MiniRacer::RuntimeError (Error: kaboom)
```

Non-Promise results pass through unchanged, so `call_await` is a drop-in
superset of `call` (same for `eval_await`/`eval`).

To use `await` outside of a function, pass `module: true` to `eval_await`. See
[Modules and npm packages](#modules-and-npm-packages).

A promise that never settles blocks forever, just like an infinite loop. The
`timeout:` option and `Context#stop` both interrupt it, raising
`MiniRacer::ScriptTerminatedError`.

Calling `call_await` or `eval_await` recursively on the same context from an
attached Ruby callback is not supported and raises `MiniRacer::RuntimeError`.
V8 cannot run the nested microtask checkpoint needed to settle such a call.
Synchronous nested `call` and `eval` remain supported.

`call_await` and `eval_await` are not currently supported on TruffleRuby.

### Unhandled promise rejections

By default, `call_await` and `eval_await` report a rejection of the promise
**returned** to them, but not of a promise the script forgot to await. On
CRuby, pass `raise_on_unhandled_rejection: true` to catch those mistakes too:

```ruby
context = MiniRacer::Context.new(raise_on_unhandled_rejection: true)
context.eval(<<~JS)
  async function save() { throw new Error("save failed") }
  async function run() { save(); return 42 }
JS
context.call_await("run")
# raises MiniRacer::RuntimeError (Error: save failed) instead of returning 42
```

This also works with `eval`, `call`, `load` and `pump_message_loop`. MiniRacer
checks after microtasks run, before returning to Ruby or waiting for another
task. A `.catch()` added in the same turn, even by a microtask, counts. Adding
one in a later `eval` is too late. If several promises are still unhandled,
MiniRacer raises the first rejection. A synchronous exception or a rejection
of the awaited promise takes precedence.

### Microtask checkpoints

V8 drains its microtask queue (e.g. callbacks queued via `Promise.resolve().then(...)`) automatically when script execution returns to the embedder, so most code "just works":

```ruby
context = MiniRacer::Context.new
context.eval(<<~JS)
  let x = 0;
  Promise.resolve().then(() => x = 99);
JS
context.eval("x")
# => 99
```

When JavaScript invokes a Ruby callback synchronously and you need queued microtasks to drain mid-execution — e.g. for spec-compliant ordering across a chain of synchronous `dispatchEvent` listeners — call `context.perform_microtask_checkpoint` from the callback:

```ruby
context = MiniRacer::Context.new
context.attach("drain", -> { context.perform_microtask_checkpoint })
context.eval(<<~JS)
  globalThis.log = [];
  Promise.resolve().then(() => log.push("microtask"));
  log.push("before");
  drain();
  log.push("after");
JS
context.eval("log")
# => ["before", "microtask", "after"]
```

Without `drain()` the order would be `["before", "after", "microtask"]` because the microtask only runs once the outermost script returns. `perform_microtask_checkpoint` is a thin wrapper over V8's `MicrotasksScope::PerformCheckpoint`.

## Performance

The [`benchmark`](benchmark/README.md) directory contains the maintained
serialization/deserialization and transpilation benchmarks:

```sh
bundle exec ruby benchmark/run.rb --tags all
```

Because MiniRacer releases Ruby's Global VM Lock (GVL) while V8 executes
JavaScript, separate contexts can run JavaScript in parallel across Ruby
threads.

## Source Maps

On CRuby, pass `source_maps: true` to show the original file, line and column in
`MiniRacer::RuntimeError#backtrace`. Build with a final inline source map
(e.g. webpack `devtool: "inline-source-map"` or esbuild `--sourcemap=inline`):

```ruby
context = MiniRacer::Context.new(source_maps: true)
context.load("dist/main.js")
# Or: context.eval(bundle, filename: "main.js")
context.call("App.renderComponent")
```

Use a distinct `filename:` for each bundle passed to `eval` or `eval_await`.
`load` uses the path. Later calls use the most recent map for that filename in
that context. Function names, JavaScript's `error.stack` and captured error
values stay as V8 reported them.

MiniRacer removes the trailing base64 JSON directive before sending the script
to V8. Contexts in the same Ruby process share identical maps. The first error
in a mapped script decodes the map and indexes it up to the requested position.
That work runs in Ruby, outside V8's `timeout` and `max_memory` limits. Use this
option with trusted bundles. Disposing the last context using a map lets Ruby
collect it.

MiniRacer supports flat version 3 maps in a final `//# sourceMappingURL=data:`
comment with base64-encoded JSON. It never follows map URLs or reads files
named by a map. Unmapped frames keep the generated location.
For separate `.map` files or mapping JavaScript's own stack strings, see the
[JavaScript source-map-support example](./examples/source-map-support/).

## Installation

Add this line to your application's Gemfile:

```ruby
gem "mini_racer"
```

And then execute:

```terminal
$ bundle
```

Or install it yourself as:

```terminal
$ gem install mini_racer
```

A native package includes one private V8 library and a small adapter for each
supported Ruby ABI. It needs no compiler, system V8, Node.js, or install-time
downloads beyond the gem itself.

For a **source or Git dependency** on CRuby, you need Ruby headers, a C
compiler, Make, and a matching engine. Set `MINI_RACER_ENGINE_DIR` to a trusted
engine directory, or opt into a checksum-verified download with
`MINI_RACER_DOWNLOAD_ENGINE=1 bundle install` when this revision has a published
engine. Neither installation nor `require` starts a V8 build.

Working on MiniRacer itself? See [Contributing](#contributing) instead.

## Similar Projects

### therubyracer

* https://github.com/cowboyd/therubyracer
* Most comprehensive bridge available
* Provides the ability to "eval" JavaScript
* Provides the ability to invoke Ruby code from JavaScript
* Hold references to JavaScript objects and methods in your Ruby code
* Hold references to Ruby objects and methods in JavaScript code
* Uses libv8, so installation is fast
* Supports timeouts for JavaScript execution
* Does not release global interpreter lock, so performance is constrained to a single thread
* Currently (May 2016) only supports v8 version 3.16.14 (Released approx November 2013), plans to upgrade by July 2016
* Supports execjs

### v8eval

* https://github.com/sony/v8eval
* Provides the ability to "eval" JavaScript using the latest V8 engine
* Does not depend on the [libv8](https://github.com/cowboyd/libv8) gem, installation can take 10-20 mins as V8 needs to be downloaded and compiled.
* Does not release global interpreter lock when executing JavaScript
* Does not allow you to invoke Ruby code from JavaScript
* Multi runtime support due to SWIG based bindings
* Supports a JavaScript debugger
* Does not support timeouts for JavaScript execution
* No support for execjs (can not be used with Rails uglifier and coffeescript gems)

### therubyrhino

* https://github.com/cowboyd/therubyrhino
* API compatible with therubyracer
* Uses Mozilla's Rhino engine https://github.com/mozilla/rhino
* Requires JRuby
* Support for timeouts for JavaScript execution
* Concurrent cause .... JRuby
* Supports execjs

## Community

Libraries and integrations built with MiniRacer:

- [Humid](https://github.com/thoughtbot/humid) — JavaScript server-side rendering helpers for Rails.
- [ExecJS](https://github.com/rails/execjs) — A common interface for executing JavaScript from Ruby, with a MiniRacer runtime.
- [Opal](https://github.com/opal/opal) — A Ruby-to-JavaScript compiler with a MiniRacer CLI runner.
- [Handlebars::Engine](https://github.com/gi/handlebars-ruby) — A complete Ruby interface to Handlebars.js.
- [Minibars](https://github.com/combinaut/minibars) — A lightweight Handlebars.rb replacement built on MiniRacer.
- [Rtlcss](https://github.com/discourse/rtlcss) — Runs rtlcss from Ruby to convert stylesheets between LTR and RTL.
- [MessageFormat](https://github.com/discourse/messageformat) — Compiles MessageFormat messages from Ruby using `@messageformat/core`.
- [feelin](https://github.com/ekzo-dev/ruby-feelin) — Evaluates DMN FEEL expressions from Ruby.
- [parse-css](https://github.com/camertron/parse-css) — Parses CSS, including nested CSS, through the JavaScript parse-css library.

### Notable users

- [Discourse](https://github.com/discourse/discourse) — A large Rails application using MiniRacer for JavaScript compilation and processing.
- [rack-mini-profiler](https://github.com/MiniProfiler/rack-mini-profiler) — Uses MiniRacer in its JavaScript build tooling.

## Contributing

Bug reports and pull requests are welcome on [GitHub](https://github.com/rubyjs/mini_racer).
Please follow our [code of conduct](CODE_OF_CONDUCT.md).

### Set up a checkout

**You don't need to build V8 to work on Ruby, tests, or the C adapter** if a
matching engine is available. Install a supported Ruby with its development
headers, Bundler, Make and a C compiler. From the repository root:

```sh
bin/setup
bundle exec rake test
bundle exec rake lint
```

`bin/setup` runs `bundle install` and `bundle exec rake compile`. On CRuby,
`compile` builds only the small Ruby adapter. It reuses a local engine or
fetches the release for your platform and verifies it against
[`engines.lock`](engines.lock). It never checks out V8. TruffleRuby needs the
GraalVM JavaScript component instead and skips the native build.

**No matching engine?** If this checkout's engine isn't released yet, choose one
of these setup commands instead of plain `bin/setup`:

* **Reuse a build:** `bin/setup --engine /path/to/engine`. For example, point
  it at `../another-checkout/lib/mini_racer/engine` or a trusted, unpacked
  `engine-<platform>` build. Setup checks the build ID, platform and file
  checksums, then caches the engine for future compiles. Only import native
  code you trust. [Where to get an engine](tools/v8/README.md#reuse-an-engine).
* **Build locally:** `bin/setup --build-v8`. This downloads upstream sources
  and toolchains and needs tens of GB of free disk space. Check the
  [build prerequisites](tools/v8/README.md#build-v8-locally) first.

### While developing

| What changed? | What to run |
| --- | --- |
| Ruby or tests | `bundle exec rake test` |
| C adapter (`mini_racer_extension.c`, `serde.c`) or Ruby version | `bundle exec rake compile test` |
| C++ bridge, shared headers, V8 pin or engine build recipe | `bundle exec rake v8:build compile test` |

The V8 build is incremental. **Don't clean between edits.** To run one test
file, use `bundle exec ruby -Itest test/mini_racer_test.rb`. For docs or
lint-only work, `bundle install` and `bundle exec rake lint` need no engine.

## License

The gem is available as open source under the terms of the [MIT License](http://opensource.org/licenses/MIT).
