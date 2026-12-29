require "open3"
require "rbconfig"
require "test_helper"
require_relative "support/thread_wait"
require "timeout"

class MiniRacerAsyncTest < Minitest::Test
  include ThreadWait

  def setup
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not implement call_await/eval_await"
    end
  end

  def test_call_await_returns_settled_value
    context = MiniRacer::Context.new
    context.eval("async function f(x) { return x * 2 }")
    assert_equal 42, context.call_await("f", 21)
  end

  def test_call_await_passes_arguments_exactly
    context = MiniRacer::Context.new
    context.eval("async function count() { return arguments.length }")
    assert_equal 3, context.call_await("count", 1, 2, 3)
    assert_equal 0, context.call_await("count")
  end

  def test_call_await_microtask_chain
    context = MiniRacer::Context.new
    context.eval(<<~JS)
      async function chain() {
        let n = 0;
        for (let i = 0; i < 100; i++) {
          await Promise.resolve();
          n++;
        }
        return n;
      }
    JS
    assert_equal 100, context.call_await("chain")
  end

  def test_call_await_non_promise_passthrough
    context = MiniRacer::Context.new
    context.eval("function sync(x) { return x + 1 }")
    assert_equal 42, context.call_await("sync", 41)
  end

  def test_call_await_rejection_raises_runtime_error
    context = MiniRacer::Context.new
    context.eval("async function boom() { throw new Error('kaboom') }")
    err = assert_raises(MiniRacer::RuntimeError) { context.call_await("boom") }
    assert_includes err.message, "kaboom"
  end

  def test_call_await_rejection_with_non_error_value
    context = MiniRacer::Context.new
    context.eval("function nope() { return Promise.reject('just a string') }")
    assert_raises(MiniRacer::RuntimeError) { context.call_await("nope") }
  end

  def test_unhandled_rejections_are_silent_by_default
    context = MiniRacer::Context.new
    assert_equal 42, context.eval("Promise.reject('ignored'); 42")
  end

  def test_eval_and_call_raise_on_unhandled_rejection
    context = MiniRacer::Context.new(raise_on_unhandled_rejection: true)
    err =
      assert_raises(MiniRacer::RuntimeError) do
        context.eval("Promise.reject('from eval'); 42")
      end
    assert_includes err.message, "from eval"

    context.eval(
      "function fail() { return Promise.reject(new Error('from call')) }",
      filename: "failure.js"
    )
    err = assert_raises(MiniRacer::RuntimeError) { context.call("fail") }
    assert_includes err.message, "from call"
    assert_includes err.backtrace.first, "failure.js"
  end

  def test_await_raises_on_detached_rejection_even_when_outer_promise_fulfills
    context = MiniRacer::Context.new(raise_on_unhandled_rejection: true)
    context.eval(<<~JS)
      async function inner() { await null; throw new Error('detached') }
      async function outer() { inner(); return 42 }
    JS
    err =
      assert_raises(MiniRacer::RuntimeError) { context.eval_await("outer()") }
    assert_includes err.message, "detached"
    err = assert_raises(MiniRacer::RuntimeError) { context.call_await("outer") }
    assert_includes err.message, "detached"
  end

  def test_rejections_handled_in_the_same_turn_do_not_raise
    context = MiniRacer::Context.new(raise_on_unhandled_rejection: true)
    result = context.eval(<<~JS)
      Promise.reject('immediate').catch(() => {});
      const p = Promise.reject('later');
      Promise.resolve().then(() => p.catch(() => {}));
      42
    JS
    assert_equal 42, result
  end

  def test_first_still_unhandled_rejection_wins
    context = MiniRacer::Context.new(raise_on_unhandled_rejection: true)
    err = assert_raises(MiniRacer::RuntimeError) { context.eval(<<~JS) }
        const handled = Promise.reject('handled');
        Promise.reject('first');
        Promise.reject('second');
        handled.catch(() => {});
      JS
    assert_equal "first", err.message
    assert_equal 42, context.eval("42")
  end

  def test_outer_eval_can_handle_rejection_from_nested_eval
    context = MiniRacer::Context.new(raise_on_unhandled_rejection: true)
    context.attach(
      "rubyReject",
      proc do
        context.eval("globalThis.p = Promise.reject('nested'); void 0")
        context.perform_microtask_checkpoint
      end
    )
    assert_equal 42, context.eval("rubyReject(); p.catch(() => {}); 42")
    assert_raises(MiniRacer::RuntimeError) { context.eval("rubyReject()") }
  end

  def test_awaited_rejection_is_reported_only_once
    context = MiniRacer::Context.new(raise_on_unhandled_rejection: true)
    err =
      assert_raises(MiniRacer::RuntimeError) do
        context.eval_await(
          "Promise.reject('detached'); Promise.reject('awaited')"
        )
      end
    assert_equal "awaited", err.message
    assert_equal 2, context.eval("1 + 1")
  end

  def test_exception_does_not_leave_a_stale_rejection
    context = MiniRacer::Context.new(raise_on_unhandled_rejection: true)
    err =
      assert_raises(MiniRacer::RuntimeError) do
        context.eval("Promise.reject('stale'); throw new Error('primary')")
      end
    assert_includes err.message, "primary"
    assert_equal 2, context.eval("1 + 1")
  end

  def test_unhandled_rejection_while_awaiting_a_pending_promise
    context = MiniRacer::Context.new(raise_on_unhandled_rejection: true)
    err =
      assert_raises(MiniRacer::RuntimeError) do
        Timeout.timeout(WAIT_TIMEOUT) do
          context.eval_await(
            "Promise.reject('detached'); new Promise(() => {})"
          )
        end
      end
    assert_equal "detached", err.message
  end

  def test_unhandled_rejection_from_pumped_task
    context = MiniRacer::Context.new(raise_on_unhandled_rejection: true)
    context.eval(<<~JS)
      const cell = new Int32Array(new SharedArrayBuffer(4));
      Atomics.waitAsync(cell, 0, 0).value.then(() => { throw 'pumped' });
      Atomics.notify(cell, 0);
    JS
    err =
      assert_raises(MiniRacer::RuntimeError) do
        nil while context.pump_message_loop
      end
    assert_equal "pumped", err.message
    assert_equal 42, context.eval("42")
  end

  def test_rejection_with_a_ruby_callback_error
    context = MiniRacer::Context.new(raise_on_unhandled_rejection: true)
    context.attach("fail", proc { raise ArgumentError, "callback failed" })
    assert_raises(ArgumentError) do
      context.eval("Promise.resolve().then(fail)")
    end

    # A caught callback exception is just a JavaScript Error on a later turn.
    context.eval("try { fail() } catch (e) { globalThis.saved = e }; void 0")
    err =
      assert_raises(MiniRacer::RuntimeError) do
        context.eval("Promise.reject(saved)")
      end
    assert_includes err.message, "callback failed"
  end

  def test_unhandled_rejection_from_result_getter
    context = MiniRacer::Context.new(raise_on_unhandled_rejection: true)
    err =
      assert_raises(MiniRacer::RuntimeError) do
        context.eval(
          "({ get field() { Promise.reject('getter'); return 42 } })"
        )
      end
    assert_equal "getter", err.message
  end

  def test_call_await_non_existing_function
    context = MiniRacer::Context.new
    assert_raises(MiniRacer::RuntimeError) { context.call_await("missing") }
  end

  def test_eval_await_top_level_promise
    context = MiniRacer::Context.new
    result =
      context.eval_await(
        "(async () => { await Promise.resolve(); return 6 * 7 })()"
      )
    assert_equal 42, result
  end

  def test_eval_await_non_promise
    context = MiniRacer::Context.new
    assert_equal 2, context.eval_await("1 + 1")
  end

  def test_eval_await_filename
    context = MiniRacer::Context.new
    err =
      assert_raises(MiniRacer::RuntimeError) do
        context.eval_await("Promise.reject(new Error('x'))", filename: "foo.js")
      end
    assert_match(/foo\.js/, err.backtrace[0])
  end

  def test_eval_await_module_with_top_level_await
    context = MiniRacer::Context.new
    logged = []
    context.attach("console.log", proc { |*args| logged << args })
    source = 'await Promise.resolve(console.log("🎉"));'
    assert_equal({}, context.eval_await(source, module: true))
    assert_equal [["🎉"]], logged

    # still a plain script otherwise
    assert_raises(MiniRacer::ParseError) { context.eval_await(source) }
    assert_equal 2, context.eval_await("1 + 1", module: false)
  end

  def test_eval_await_module_returns_exports
    context = MiniRacer::Context.new
    exports = context.eval_await(<<~JS, module: true)
        export let count = 1;
        export const date = new Date(0);
        export const nothing = undefined;
        export function greet() {}
        export default { nested: [1, 2] };
        const value = "日本語";
        export { value as "0", value as "__proto__", value as then };
        await Promise.resolve();
        count++;
      JS
    assert_instance_of MiniRacer::JavaScriptFunction, exports.delete("greet")
    assert_equal(
      {
        "0" => "日本語",
        "__proto__" => "日本語",
        "count" => 2,
        "date" => Time.at(0),
        "default" => {
          "nested" => [1, 2]
        },
        "nothing" => nil,
        "then" => "日本語"
      },
      exports
    )
  end

  def test_eval_await_module_has_its_own_scope
    context = MiniRacer::Context.new
    context.eval_await(<<~JS, module: true)
        var local = this === undefined ? 2 : 0;
        globalThis.double = (x) => x * local;
      JS
    assert_equal "undefined", context.eval("typeof local")
    assert_equal 42, context.call("double", 21)
  end

  def test_eval_await_module_errors
    context = MiniRacer::Context.new
    err =
      assert_raises(MiniRacer::ParseError) do
        context.eval_await("export const = 1", filename: "a.mjs", module: true)
      end
    assert_includes err.message, "a.mjs:1:"

    context.attach("rubyBoom", proc { raise ArgumentError, "ruby boom" })
    ["", "await null;"].each do |prefix|
      err =
        assert_raises(MiniRacer::RuntimeError) do
          context.eval_await(
            "#{prefix} throw new TypeError('kaboom')",
            filename: "a.mjs",
            module: true
          )
        end
      assert_equal "TypeError: kaboom", err.message
      assert_match(/a\.mjs:1:/, err.backtrace[0])

      err =
        assert_raises(ArgumentError) do
          context.eval_await("#{prefix} rubyBoom()", module: true)
        end
      assert_equal "ruby boom", err.message
    end
  end

  def test_eval_await_module_rejects_imports
    # The flag for "import source" can't be turned off again
    script = <<~'RUBY'
      require "mini_racer"

      MiniRacer::Platform.set_flags!(:js_source_phase_imports)
      context = MiniRacer::Context.new
      [
        "import './dep.js'",
        "import x from './dep.js'",
        "export * from './dep.js'",
        "import source x from './dep.js'"
      ].each do |source|
        context.eval_await(source, module: true)
        abort "no error: #{source}"
      rescue MiniRacer::RuntimeError => e
        abort e.message unless e.message.include?("Cannot import './dep.js'")
      end

      begin
        context.eval_await("await import('./dep.js')", module: true)
        abort "no error: import()"
      rescue MiniRacer::RuntimeError
      end
      abort "context is unusable" unless context.eval("1 + 1") == 2
    RUBY
    _stdout, stderr, status =
      Open3.capture3(
        RbConfig.ruby,
        "-I#{File.expand_path("../lib", __dir__)}",
        "-e",
        script
      )

    assert status.success?, stderr
  end

  def test_eval_await_module_hits_timeout
    context = MiniRacer::Context.new(timeout: 200)
    [
      "await new Promise(() => {})",
      "for (;;) {}",
      "await null; for (;;) {}",
      "for (;;) await null"
    ].each do |source|
      assert_raises(MiniRacer::ScriptTerminatedError, source) do
        Timeout.timeout(5) { context.eval_await(source, module: true) }
      end
      assert_equal(
        { "a" => 1 },
        context.eval_await("export const a = await 1", module: true)
      )
    end
  end

  def test_eval_await_module_stopped_as_it_finishes
    context = MiniRacer::Context.new
    context.attach("stopNow", proc { context.stop })
    ["", "await null;"].each do |prefix|
      assert_raises(MiniRacer::ScriptTerminatedError) do
        context.eval_await(
          "export const a = 1; #{prefix} stopNow()",
          module: true
        )
      end
      assert_equal 2, context.eval("1 + 1")
    end
  end

  def test_eval_await_module_hits_max_memory
    context = MiniRacer::Context.new(max_memory: 20_000_000)
    assert_raises(MiniRacer::V8OutOfMemoryError) do
      context.eval_await(<<~JS, module: true)
          const kept = [];
          await null;
          for (;;) kept.push(new Array(10_000).fill(1.5));
        JS
    end
    assert_equal 2, context.eval("1 + 1")
  end

  def test_call_await_ruby_callback_in_awaited_chain
    context = MiniRacer::Context.new
    context.attach("rubyAdd", proc { |a, b| a + b })
    context.eval(<<~JS)
      async function viaRuby() {
        await Promise.resolve();
        return rubyAdd(20, 22);
      }
    JS
    assert_equal 42, context.call_await("viaRuby")
  end

  def test_call_await_ruby_callback_exception_propagates
    context = MiniRacer::Context.new
    context.attach("rubyBoom", proc { raise "ruby boom" })
    context.eval(<<~JS)
      async function boomRuby() {
        await Promise.resolve();
        return rubyBoom();
      }
    JS
    err = assert_raises(RuntimeError) { context.call_await("boomRuby") }
    assert_includes err.message, "ruby boom"
  end

  def test_nested_call_await_fails_instead_of_deadlocking
    context = MiniRacer::Context.new
    context.attach("rubyCallsAsync", proc { context.call_await("inner") })
    context.eval(<<~JS)
      async function inner() {
        await Promise.resolve();
        return 42;
      }

      async function outer() {
        await Promise.resolve();
        return rubyCallsAsync();
      }
    JS

    err =
      assert_raises(MiniRacer::RuntimeError) do
        Timeout.timeout(2) { context.call_await("outer") }
      end
    assert_includes err.message, "nested call_await/eval_await"
    assert_equal 2, context.eval("1 + 1")
  end

  def test_nested_eval_await_fails_instead_of_deadlocking
    context = MiniRacer::Context.new
    context.attach(
      "rubyEvalsAsync",
      proc do
        context.eval_await(
          "(async () => { await Promise.resolve(); return 42 })()"
        )
      end
    )
    context.eval(<<~JS)
      async function outer() {
        await Promise.resolve();
        return rubyEvalsAsync();
      }
    JS

    err =
      assert_raises(MiniRacer::RuntimeError) do
        Timeout.timeout(2) { context.call_await("outer") }
      end
    assert_includes err.message, "nested call_await/eval_await"
    assert_equal 2, context.eval("1 + 1")
  end

  def test_eval_await_delayed_task
    context = MiniRacer::Context.new
    result = context.eval_await(<<~JS)
        (async () => {
          const i32 = new Int32Array(new SharedArrayBuffer(4));
          return (await Atomics.waitAsync(i32, 0, 0, 20).value);
        })()
      JS
    assert_equal "timed-out", result
  end

  def test_nested_sync_call_does_not_consume_stop
    context = MiniRacer::Context.new
    nested_terminated = false
    context.eval("function inner() { return 1 }")
    context.attach(
      "stopAndCall",
      proc do
        context.stop
        begin
          context.call("inner")
        rescue MiniRacer::ScriptTerminatedError
          nested_terminated = true
        end
        nil
      end
    )

    assert_raises(MiniRacer::ScriptTerminatedError) do
      context.eval("stopAndCall(); 42")
    end
    assert nested_terminated
    assert_equal 2, context.eval("1 + 1")
  end

  def test_nested_sync_eval_does_not_consume_timeout
    context = MiniRacer::Context.new(timeout: 100)
    nested_terminated = false
    context.attach(
      "runSlowEval",
      proc do
        begin
          context.eval("while (true) {}")
        rescue MiniRacer::ScriptTerminatedError
          nested_terminated = true
        end
        nil
      end
    )

    assert_raises(MiniRacer::ScriptTerminatedError) do
      Timeout.timeout(WAIT_TIMEOUT) do
        context.eval("runSlowEval(); while (true) {}")
      end
    end
    assert nested_terminated
    assert_equal 2, context.eval("1 + 1")
  end

  def test_timeout_survives_nested_sync_call
    context = MiniRacer::Context.new(timeout: 200)
    context.attach("rubyCallsSync", proc { context.call("inner") })
    context.eval(<<~JS)
      function inner() {
        return 42;
      }

      async function outer() {
        await Promise.resolve();
        rubyCallsSync();
        return new Promise(() => {});
      }
    JS

    assert_raises(MiniRacer::ScriptTerminatedError) do
      Timeout.timeout(WAIT_TIMEOUT) { context.call_await("outer") }
    end
    assert_equal 2, context.eval("1 + 1")
  end

  def test_never_settling_promise_hits_timeout
    context = MiniRacer::Context.new(timeout: 200)
    assert_raises(MiniRacer::ScriptTerminatedError) do
      Timeout.timeout(WAIT_TIMEOUT) do
        context.eval_await("new Promise(() => {})")
      end
    end
    assert_equal 2, context.eval("1 + 1")
  end

  def test_await_from_pumped_callback_fails_without_hanging
    context = MiniRacer::Context.new
    nested_error = nil
    context.attach(
      "nestedAwait",
      proc do
        context.eval_await("new Promise(() => {})")
      rescue MiniRacer::RuntimeError => error
        nested_error = error
      end
    )
    context.eval(<<~JS)
      const i32 = new Int32Array(new SharedArrayBuffer(4));
      Atomics.waitAsync(i32, 0, 0).value.then(() => nestedAwait());
      Atomics.notify(i32, 0);
    JS

    Timeout.timeout(WAIT_TIMEOUT) do
      nil while !nested_error && context.pump_message_loop
    end
    refute_nil nested_error
    assert_includes nested_error.message, "nested call_await/eval_await"
    assert_equal 2, context.eval("1 + 1")
  end

  def test_pump_message_loop_does_not_consume_stop
    context = MiniRacer::Context.new
    context.attach(
      "stopAndPump",
      proc do
        context.stop
        context.pump_message_loop
      end
    )

    assert_raises(MiniRacer::ScriptTerminatedError) do
      context.eval("stopAndPump(); 42")
    end
    assert_equal 2, context.eval("1 + 1")
  end

  def test_sync_stop_does_not_leave_a_wakeup_task
    # PumpMessageLoop can also run V8's unrelated, periodically queued tasks.
    # Use a fresh process so accumulated work from other tests cannot make this
    # assertion report one of those tasks as the stop wakeup under test.
    script = <<~'RUBY'
      require "mini_racer"

      context = MiniRacer::Context.new
      context.attach("stopNow", proc { context.stop })

      begin
        context.eval("stopNow(); 42")
        abort "eval was not terminated"
      rescue MiniRacer::ScriptTerminatedError
      end

      abort "stop left a task queued" if context.pump_message_loop
      abort "context is unusable" unless context.eval("1 + 1") == 2
    RUBY
    _stdout, stderr, status =
      Open3.capture3(
        RbConfig.ruby,
        "-I#{File.expand_path("../lib", __dir__)}",
        "-e",
        script
      )

    assert status.success?, stderr
  end

  def test_new_contexts_do_not_inherit_tasks_from_dead_ones
    # V8 finds an isolate's queued tasks by its address, which a later isolate
    # can reuse. Fresh processes make sure that only the contexts below could
    # have left anything behind.
    script = <<~'RUBY'
      require "mini_racer"

      Thread.new { sleep 10; warn "timed out"; exit! 1 }
      MiniRacer::Platform.set_flags!(:single_threaded) if ARGV == ["single"]
      timer_barrier = MiniRacer::Context.new
      20.times do
        context = MiniRacer::Context.new
        context.eval(<<~JS)
          const i32 = new Int32Array(new SharedArrayBuffer(4));
          for (let i = 0; i < 50; i++) Atomics.waitAsync(i32, 0, 0, 1);
          0;
        JS
        context.dispose
        context = nil
        GC.start
      end
      # Wait on V8's own delayed-task clock past the 1ms timers queued above.
      timer_barrier.eval_await(
        "Atomics.waitAsync(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 2).value"
      )

      20.times do
        context = MiniRacer::Context.new
        ran = 0
        ran += 1 while context.pump_message_loop
        abort "new context ran #{ran} old tasks" if ran >= 50
      end
      timer_barrier.dispose
    RUBY
    %w[default single].each do |platform|
      _stdout, stderr, status =
        Open3.capture3(
          RbConfig.ruby,
          "-I#{File.expand_path("../lib", __dir__)}",
          "-e",
          script,
          platform
        )

      assert status.success?, "#{platform} platform: #{stderr}"
    end
  end

  def test_eval_await_preserves_max_memory_error
    # Less than an empty context uses.
    context = MiniRacer::Context.new(max_memory: 50_000)
    forced_gc = false
    context.attach(
      "forceGc",
      proc do
        forced_gc = true
        context.low_memory_notification
      end
    )

    assert_raises(MiniRacer::V8OutOfMemoryError) do
      Timeout.timeout(2) do
        # Trigger GC from a microtask while eval_await owns the pending promise.
        context.eval_await(<<~JS)
          Promise.resolve().then(() => forceGc());
          new Promise(() => {});
        JS
      end
    end
    assert forced_gc
    assert_equal 2, context.eval("1 + 1")
  end

  def test_eval_await_and_call_await_check_external_memory_before_waiting
    context = MiniRacer::Context.new(max_memory: 10_000_000)

    assert_raises(MiniRacer::V8OutOfMemoryError) do
      Timeout.timeout(WAIT_TIMEOUT) { context.eval_await(<<~JS) }
          const pending = new Promise(() => {});
          globalThis.kept = new SharedArrayBuffer(9_999_000);
          pending;
        JS
    end
    assert_equal 42, context.eval("globalThis.kept = null; 42")

    context.eval(<<~JS)
      function holdAndWait() {
        const pending = new Promise(() => {});
        globalThis.kept = new SharedArrayBuffer(9_999_000);
        return pending;
      }
    JS
    assert_raises(MiniRacer::V8OutOfMemoryError) do
      Timeout.timeout(WAIT_TIMEOUT) { context.call_await("holdAndWait") }
    end
    assert_equal 42, context.eval("globalThis.kept = null; 42")

    # External buffer retained in an earlier eval, then heap growth pushes
    # combined usage past max_memory before blocking on a pending promise.
    # Doubles keep the heap allocation at 3.2 MB even with pointer compression.
    assert_equal 7_500_000,
                 context.eval(
                   "globalThis.sab = new SharedArrayBuffer(7_500_000); globalThis.sab.byteLength"
                 )
    assert_raises(MiniRacer::V8OutOfMemoryError) do
      Timeout.timeout(WAIT_TIMEOUT) { context.eval_await(<<~JS) }
          globalThis.heap = new Array(400_000).fill(1.5);
          new Promise(() => {});
        JS
    end
    assert_equal 42,
                 context.eval(
                   "globalThis.sab = null; globalThis.heap = null; 42"
                 )
  ensure
    context&.dispose
  end

  def test_never_settling_promise_interrupted_by_stop
    context = MiniRacer::Context.new
    started = Queue.new
    context.attach(
      "started",
      proc do
        started << true
        nil
      end
    )
    awaiter = Thread.current
    stopper =
      Thread.new do
        unless started.pop(timeout: WAIT_TIMEOUT)
          raise "eval_await did not start"
        end
        wait_for_block(awaiter, "eval_await")
        context.stop
      end
    assert_raises(MiniRacer::ScriptTerminatedError) do
      Timeout.timeout(WAIT_TIMEOUT) do
        context.eval_await("started(); new Promise(() => {})")
      end
    end
    assert stopper.join(WAIT_TIMEOUT), "stopper thread did not finish"
    stopper.value
    assert_equal 2, context.eval("1 + 1")
  ensure
    stopper&.kill if stopper&.alive?
    stopper&.join(WAIT_TIMEOUT)
    context&.dispose
  end

  def test_never_settling_promise_interrupted_by_thread_kill
    context = MiniRacer::Context.new
    started = Queue.new
    context.attach(
      "started",
      proc do
        started << true
        nil
      end
    )
    thread =
      Thread.new do
        context.eval_await("started(); new Promise(() => {})")
      rescue MiniRacer::ScriptTerminatedError
        nil
      end
    assert started.pop(timeout: WAIT_TIMEOUT), "eval_await did not start"
    wait_for_block(thread, "eval_await")
    thread.kill
    assert thread.join(WAIT_TIMEOUT), "awaiting thread did not stop"
    assert_equal 2, context.eval("1 + 1")
  ensure
    thread&.kill if thread&.alive?
    thread&.join(WAIT_TIMEOUT)
    context&.dispose
  end

  def test_call_sync_does_not_await
    context = MiniRacer::Context.new
    context.eval("async function f() { return 42 }")
    assert_equal({}, context.call("f"))
  end

  def test_dispose_after_call_await
    context = MiniRacer::Context.new
    context.eval("async function f() { return 1 }")
    assert_equal 1, context.call_await("f")
    context.dispose
    assert_raises(MiniRacer::ContextDisposedError) { context.call_await("f") }
  end

  def test_unhandled_rejections_keep_their_order_when_many_are_handled
    context = MiniRacer::Context.new(raise_on_unhandled_rejection: true)
    [10, 100, 1000].each do |count|
      # Handles all but three of them, oldest first.
      err = assert_raises(MiniRacer::RuntimeError) { context.eval(<<~JS) }
          (() => {
            const all = Array.from({length: #{count}}, (_, i) => Promise.reject("nr " + i));
            const keep = [3, 7, #{count - 1}];
            all.forEach((p, i) => { if (!keep.includes(i)) p.catch(() => {}) });
          })()
        JS
      assert_equal "nr 3", err.message
      assert_equal count, context.eval(<<~JS)
          (() => {
            const all = Array.from({length: #{count}}, (_, i) => Promise.reject(i));
            all.forEach(p => p.catch(() => {}));
            return all.length;
          })()
        JS
    end
  end

  def test_handled_rejections_are_dropped_before_the_turn_ends
    context = MiniRacer::Context.new(raise_on_unhandled_rejection: true)
    handles = []
    context.attach(
      "measure",
      proc { handles << context.heap_stats[:used_global_handles_size] }
    )
    # A batch never has its newest rejection handled first.
    context.eval(<<~JS)
      measure();
      for (const size of [2, 30, 1000]) {
        for (let i = 0; i < 100_000 / size; i++) {
          const batch = Array.from({length: size}, () => Promise.reject(0));
          for (const p of batch) p.catch(() => {});
        }
        measure();
      }
    JS
    first, *rest = handles
    rest.each { |size| assert_operator size - first, :<, 200_000 }
  end

  def test_stop_before_perform_microtask_checkpoint
    context = MiniRacer::Context.new
    context.stop
    assert_nil context.perform_microtask_checkpoint
    assert_equal 2, context.eval("1 + 1")
  end

  # In a subprocess, because the scripts never end if this doesn't work.
  def test_stop_and_timeout_in_nested_jobs_end_the_enclosing_call
    script = <<~'RUBY'
      require "mini_racer"

      Thread.new { sleep 10; warn "timed out"; exit! 1 }
      MiniRacer::Platform.set_flags!(:single_threaded) if ARGV == ["single"]

      microtask = "Promise.resolve().then(job); drain()"
      # The registry's callback runs in a task.
      finalizer = <<~JS
        var registry = new FinalizationRegistry(job);
        (() => { for (let i = 0; i < 10; i++) registry.register({}, i) })();
        collect();
        for (let i = 0; i < 20; i++) pump()
      JS
      [microtask, finalizer].each do |source|
        [nil, 200].each do |timeout|
          context = MiniRacer::Context.new(timeout: timeout || 0)
          context.attach("stopNow", proc { context.stop unless timeout })
          context.attach("drain", proc { context.perform_microtask_checkpoint })
          context.attach("pump", proc { context.pump_message_loop })
          context.eval("var ran = false; function job() { ran = true; stopNow(); while (true) {} }")
          begin
            # Objects can only be collected in a later turn than they're registered in.
            context.attach("collect", proc { context.low_memory_notification })
            context.eval("#{source}; while (true) {}")
            abort "not terminated"
          rescue MiniRacer::ScriptTerminatedError
          end
          abort "job did not run: #{source}" unless context.eval("ran")
          abort "context is unusable" unless context.eval("1 + 1") == 2
        end
      end
    RUBY
    %w[default single].each do |platform|
      _stdout, stderr, status =
        Open3.capture3(
          RbConfig.ruby,
          "-I#{File.expand_path("../lib", __dir__)}",
          "-e",
          script,
          platform
        )

      assert status.success?, "#{platform} platform: #{stderr}"
    end
  end

  def assert_finalizer_script(script)
    prelude = <<~'RUBY'
      require "mini_racer"

      Thread.new { sleep 20; warn "timed out"; exit! 1 }
      mode, verbose = ARGV
      MiniRacer::Platform.set_flags!(:single_threaded) if mode == "single"

      def assert_equal(expected, actual)
        return if expected == actual
        raise "expected #{expected.inspect}, got #{actual.inspect}"
      end

      # Pumps until |count| objects have been finalized, and returns what that raised.
      def pump_finalizers(context, body, count = 10, pump: -> { context.pump_message_loop })
        context.eval(<<~JS)
          var finalized = 0;
          var registry = new FinalizationRegistry(() => { finalized++; #{body} });
          (() => { for (let i = 0; i < #{count}; i++) registry.register({}, i) })();
          0
        JS
        errors = []
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
        until (finalized = context.eval("finalized")) == count
          if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
            raise "finalized only #{finalized} of #{count}"
          end
          context.low_memory_notification if finalized == 0
          begin
            pump.call
          rescue StandardError => e
            errors << e
          end
        end
        errors.map { |e| [e.class, e.message.lines.first.chomp] }
      end

      context = MiniRacer::Context.new(verbose_exceptions: verbose == "true")
      context.attach("fail", proc { raise ArgumentError, "from ruby" })
      context.attach("pump", proc { context.pump_message_loop })
      nested = nil
      context.attach("nested", proc do
        nested.call
        0
      rescue ArgumentError
        1
      end)
    RUBY
    %w[default single]
      .product(%w[true false])
      .each do |args|
        _stdout, stderr, status =
          Open3.capture3(
            RbConfig.ruby,
            "-I#{File.expand_path("../lib", __dir__)}",
            "-e",
            prelude + script,
            *args
          )
        assert status.success?, "#{args}: #{stderr}"
      end
  end

  def test_pump_message_loop_raises_exceptions_from_finalizers
    assert_finalizer_script(<<~'RUBY')
      [
        -> { context.pump_message_loop },
        -> { context.eval("pump(); 0") }
      ].each do |pump|
        { "fail()" => [ArgumentError, "from ruby"],
          "throw new TypeError('from js')" =>
            [MiniRacer::RuntimeError, "TypeError: from js"] }.each do |js, error|
          assert_equal [error] * 10, pump_finalizers(context, js, pump: pump)
          assert_equal 2, context.eval("1 + 1")
        end
      end
    RUBY
  end

  def test_pump_message_loop_ignores_exceptions_that_finalizers_handle
    assert_finalizer_script(<<~'RUBY')
      context.eval("var handled = 0; Object.defineProperty(globalThis, 'hook', { get() { fail() }, set(_) { fail() } })")
      assert_equal [], pump_finalizers(context, "try { fail() } catch { handled++ }")
      assert_equal 10, context.eval("handled")

      # Or if the Ruby callback does that made a nested call
      [
        -> { context.eval("fail()") },
        -> { context.call("fail") },
        -> { context.attach("hook", proc {}) },
        -> { context.attach("hook.f", proc {}) }
      ].each do |work|
        nested = work
        context.eval("handled = 0")
        assert_equal [], pump_finalizers(context, "handled += nested()")
        assert_equal 10, context.eval("handled")
      end
    RUBY
  end

  # After the nested call, there is no Ruby exception for it anymore.
  def test_pump_message_loop_raises_saved_exceptions_as_ordinary_errors
    assert_finalizer_script(<<~'RUBY')
      context.eval("var saved; function save() { try { fail() } catch (e) { saved = e; throw e } }")
      nested = -> { context.eval("save()") }
      errors = pump_finalizers(context, "nested(); throw saved")
      assert_equal [[MiniRacer::RuntimeError, "Error: from ruby"]] * 10, errors
      assert_equal 2, context.eval("1 + 1")
    RUBY
  end

  def test_pump_message_loop_enforces_timeout_stop_and_max_memory
    context = MiniRacer::Context.new(timeout: 100)
    context.eval(<<~JS)
      const i32 = new Int32Array(new SharedArrayBuffer(4));
      Atomics.waitAsync(i32, 0, 0).value.then(() => { while (true) {} });
      Atomics.notify(i32, 0);
    JS
    assert_raises(MiniRacer::ScriptTerminatedError) do
      Timeout.timeout(WAIT_TIMEOUT) { nil while context.pump_message_loop }
    end
    assert_equal 2, context.eval("1 + 1")
    context.dispose

    # Outermost pump_message_loop surfaces Context#stop from a pumped task.
    context = MiniRacer::Context.new
    context.attach("stopNow", proc { context.stop })
    context.eval(<<~JS)
      const i32 = new Int32Array(new SharedArrayBuffer(4));
      Atomics.waitAsync(i32, 0, 0).value.then(() => { stopNow(); while (true) {} });
      Atomics.notify(i32, 0);
    JS
    assert_raises(MiniRacer::ScriptTerminatedError) do
      Timeout.timeout(WAIT_TIMEOUT) { nil while context.pump_message_loop }
    end
    assert_equal 2, context.eval("1 + 1")
    context.dispose

    # Outermost pump_message_loop surfaces V8OutOfMemoryError from a pumped task.
    context = MiniRacer::Context.new(max_memory: 10_000_000)
    context.eval(<<~JS)
      const i32 = new Int32Array(new SharedArrayBuffer(4));
      Atomics.waitAsync(i32, 0, 0).value.then(() => {
        globalThis.kept = new SharedArrayBuffer(9_999_000);
      });
      Atomics.notify(i32, 0);
    JS
    assert_raises(MiniRacer::V8OutOfMemoryError) do
      Timeout.timeout(WAIT_TIMEOUT) { nil while context.pump_message_loop }
    end
    assert_equal 2, context.eval("globalThis.kept = null; 1 + 1")
  ensure
    context&.dispose
  end

  def test_perform_microtask_checkpoint_enforces_timeout_and_max_memory
    script = <<~'RUBY'
      require "mini_racer"
      require "timeout"

      Thread.new { sleep 10; warn "timed out"; exit! 1 }
      MiniRacer::Platform.set_flags!(:single_threaded) if ARGV == ["single"]

      # Timeout when nested perform_microtask_checkpoint drains a runaway
      # microtask (outermost eval already auto-drains under MicrotasksPolicy::kAuto).
      context = MiniRacer::Context.new(timeout: 100)
      context.attach("drain", proc { context.perform_microtask_checkpoint })
      begin
        Timeout.timeout(2) do
          context.eval("Promise.resolve().then(() => { while (true) {} }); drain()")
        end
        abort "expected ScriptTerminatedError from perform_microtask_checkpoint"
      rescue MiniRacer::ScriptTerminatedError
      end
      abort "context unusable after checkpoint timeout" unless context.eval("1 + 1") == 2
      context.dispose

      # Outermost perform_microtask_checkpoint surfaces max_memory OOM.
      snapshot = MiniRacer::Snapshot.new("var big = new Uint8Array(12_000_000)")
      context = MiniRacer::Context.new(snapshot: snapshot, max_memory: 10_000_000)
      begin
        context.perform_microtask_checkpoint
        abort "expected V8OutOfMemoryError from outermost perform_microtask_checkpoint"
      rescue MiniRacer::V8OutOfMemoryError
      end
      abort "context unusable after checkpoint OOM" unless context.eval("big = null; 1 + 1") == 2
      context.dispose
    RUBY

    %w[default single].each do |mode|
      _stdout, stderr, status =
        Open3.capture3(
          RbConfig.ruby,
          "-I#{File.expand_path("../lib", __dir__)}",
          "-e",
          script,
          mode
        )
      assert status.success?, "#{mode} platform: #{stderr}"
    end
  end

  def test_eval_await_finalizer_errors_log_via_mini_racer_logger
    script = <<~'RUBY'
      require "mini_racer"
      require "timeout"

      Thread.new { sleep 20; warn "timed out"; exit! 1 }
      mode, scenario = ARGV
      MiniRacer::Platform.set_flags!(:single_threaded) if mode == "single"

      def run_finalizer_in_eval_await(context, callback_body)
        context.eval(<<~JS, filename: "finalizer_case.js")
          globalThis._resolve = null;
          globalThis._p = new Promise((r) => { globalThis._resolve = r; });
          globalThis._reg = new FinalizationRegistry(() => {
            globalThis._resolve("resolved");
            #{callback_body}
          });
          (() => { globalThis._reg.register({}, 1); })();
          0;
        JS
        context.low_memory_notification
        context.eval_await("globalThis._p")
      end

      case scenario
      when "custom_logger"
        warnings = []
        MiniRacer.logger = Struct.new(:warnings) do
          def warn(msg)
            warnings << msg
          end
        end.new(warnings)

        context = MiniRacer::Context.new
        res = run_finalizer_in_eval_await(context, 'throw new TypeError("boom in await")')
        abort "expected resolved, got #{res.inspect}" unless res == "resolved"
        abort "expected warning, got #{warnings.inspect}" unless warnings.size == 1 &&
          warnings.first.include?("mini_racer: uncaught exception:") &&
          warnings.first.include?("finalizer_case.js") &&
          warnings.first.include?("TypeError: boom in await")
        abort "context unusable" unless context.eval("1 + 1") == 2
        context.dispose

      when "nil_logger"
        MiniRacer.logger = nil
        context = MiniRacer::Context.new
        res = run_finalizer_in_eval_await(context, 'throw new TypeError("silenced")')
        abort "expected resolved, got #{res.inspect}" unless res == "resolved"
        abort "context unusable" unless context.eval("1 + 1") == 2
        context.dispose

      when "raising_standard_error_logger"
        MiniRacer.logger = Object.new.tap do |obj|
          obj.define_singleton_method(:warn) { |_msg| raise RuntimeError, "logger broke" }
        end
        context = MiniRacer::Context.new
        res = run_finalizer_in_eval_await(context, 'throw new TypeError("fallback warn")')
        abort "expected resolved, got #{res.inspect}" unless res == "resolved"
        abort "context unusable" unless context.eval("1 + 1") == 2
        context.dispose

      when "raising_interrupt_and_throw_logger"
        context = MiniRacer::Context.new
        MiniRacer.logger = Object.new.tap do |obj|
          obj.define_singleton_method(:warn) { |_msg| raise Interrupt, "stop logger" }
        end
        begin
          run_finalizer_in_eval_await(context, 'throw new TypeError("interrupt logger")')
          abort "expected Interrupt"
        rescue Interrupt
        end
        abort "context unusable after logger Interrupt" unless context.eval("1 + 1") == 2

        MiniRacer.logger = Object.new.tap do |obj|
          obj.define_singleton_method(:warn) { |_msg| throw :abort_log, :thrown }
        end
        caught = catch(:abort_log) do
          run_finalizer_in_eval_await(context, 'throw new TypeError("throw logger")')
          :not_thrown
        end
        abort "expected :thrown, got #{caught.inspect}" unless caught == :thrown
        abort "context unusable after logger throw" unless context.eval("2 + 3") == 5
        context.dispose

      when "reentrant_logger_and_nested_finalizer"
        context = MiniRacer::Context.new
        observed = []
        MiniRacer.logger = Object.new.tap do |obj|
          obj.define_singleton_method(:warn) do |msg|
            observed << msg
            v = context.eval("20 + 22")
            abort "reentrant eval failed: #{v.inspect}" unless v == 42
            context.pump_message_loop
            begin
              context.eval("throw new Error('nested logger err')")
            rescue MiniRacer::RuntimeError => e
              observed << e.message
            end
          end
        end

        nested_val = nil
        context.attach("nestedEval", proc { nested_val = context.eval("6 * 7") })
        res = run_finalizer_in_eval_await(context, 'nestedEval(); throw new TypeError("after nested")')
        abort "expected resolved, got #{res.inspect}" unless res == "resolved"
        abort "nested callback failed: #{nested_val.inspect}" unless nested_val == 42
        abort "bad observed: #{observed.inspect}" unless observed.size == 2 &&
          observed[0].include?("TypeError: after nested") &&
          observed[1].include?("Error: nested logger err")
        abort "context unusable" unless context.eval("3 + 4") == 7
        context.dispose

      when "reentrant_logger_uncaught_js_error"
        context = MiniRacer::Context.new
        MiniRacer.logger = Object.new.tap do |obj|
          obj.define_singleton_method(:warn) do |_msg|
            context.eval("throw new Error('uncaught inside logger')")
          end
        end

        res = run_finalizer_in_eval_await(context, 'throw new TypeError("reentrant uncaught")')
        abort "expected resolved, got #{res.inspect}" unless res == "resolved"
        abort "context unusable" unless context.eval("1 + 1") == 2
        context.dispose

      when "verbose_exceptions"
        warnings = []
        MiniRacer.logger = Struct.new(:warnings) do
          def warn(msg)
            warnings << msg
          end
        end.new(warnings)

        context = MiniRacer::Context.new(verbose_exceptions: true)
        res = run_finalizer_in_eval_await(context, 'throw new TypeError("verbose boom")')
        abort "expected resolved, got #{res.inspect}" unless res == "resolved"
        abort "verbose_exceptions must not log via MiniRacer.logger: #{warnings.inspect}" unless warnings.empty?
        context.dispose
      else
        abort "unknown scenario #{scenario}"
      end
    RUBY

    scenarios = %w[
      custom_logger
      nil_logger
      raising_standard_error_logger
      raising_interrupt_and_throw_logger
      reentrant_logger_and_nested_finalizer
      reentrant_logger_uncaught_js_error
      verbose_exceptions
    ]

    %w[default single]
      .product(scenarios)
      .each do |mode, scenario|
        stdout, stderr, status =
          Open3.capture3(
            RbConfig.ruby,
            "-I#{File.expand_path("../lib", __dir__)}",
            "-e",
            script,
            mode,
            scenario
          )
        assert status.success?, "#{mode}/#{scenario}: #{stderr}"

        case scenario
        when "custom_logger", "nil_logger",
             "raising_interrupt_and_throw_logger",
             "reentrant_logger_and_nested_finalizer"
          assert_equal "", stdout, "#{mode}/#{scenario} printed to stdout"
          assert_equal "", stderr, "#{mode}/#{scenario} printed to stderr"
        when "raising_standard_error_logger"
          assert_equal "", stdout, "#{mode}/#{scenario} printed to stdout"
          assert_includes stderr, "TypeError: fallback warn"
        when "reentrant_logger_uncaught_js_error"
          assert_equal "", stdout, "#{mode}/#{scenario} printed to stdout"
          assert_includes stderr, "TypeError: reentrant uncaught"
        when "verbose_exceptions"
          assert_includes stdout, "TypeError: verbose boom"
        end
      end
  end
end
