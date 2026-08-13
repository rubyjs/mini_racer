# frozen_string_literal: true

require "test_helper"
require "open3"
require "rbconfig"
require "tempfile"

class MiniRacerSingleThreadedTest < Minitest::Test
  def assert_single_threaded_script(script)
    unless RUBY_ENGINE == "ruby"
      skip "single-threaded V8 platform tests are only for CRuby"
    end

    file = Tempfile.new(%w[mini_racer_single_threaded .rb])
    file.write(<<~RUBY)
      $LOAD_PATH.unshift #{File.expand_path("../lib", __dir__).inspect}
      require "mini_racer"

      MiniRacer::Platform.set_flags!(:single_threaded)

      Thread.new do
        sleep 15
        warn "single-threaded script timed out"
        exit! 98
      end

      #{script}
    RUBY
    file.close

    stdout, stderr, status = Open3.capture3(RbConfig.ruby, file.path)
    assert status.success?, <<~MSG
      single-threaded script failed with status #{status.exitstatus}
      stdout:
      #{stdout}
      stderr:
      #{stderr}
    MSG
  ensure
    file&.unlink
  end

  def test_basic_eval_and_call
    assert_single_threaded_script <<~'RUBY'
      context = MiniRacer::Context.new
      raise "bad eval" unless context.eval("1 + 1") == 2
      context.eval("function add(a, b) { return a + b }")
      raise "bad call" unless context.call("add", 20, 22) == 42
    RUBY
  end

  # crashed with musl, where threads get a small stack by default
  def test_deep_recursion_raises
    assert_single_threaded_script <<~'RUBY'
      context = MiniRacer::Context.new
      begin
        context.eval("function f(n) { return f(n + 1) + 1 } f(0)")
        raise "expected an error"
      rescue MiniRacer::RuntimeError => e
        raise unless e.message.include?("Maximum call stack size exceeded")
      end
      raise "context unusable" unless context.eval("1 + 1") == 2
    RUBY
  end

  def test_ruby_callback_from_javascript
    assert_single_threaded_script <<~'RUBY'
      context = MiniRacer::Context.new
      context.attach("ruby_add", proc { |a, b| a + b })
      raise "bad callback result" unless context.eval("ruby_add(20, 22)") == 42
    RUBY
  end

  def test_call_await_and_eval_await
    assert_single_threaded_script <<~'RUBY'
      context = MiniRacer::Context.new
      context.eval("async function f(x) { await Promise.resolve(); return x * 2 }")
      raise "bad async call" unless context.call_await("f", 21) == 42
      raise "bad async eval" unless context.eval_await("(async () => 6 * 7)()") == 42

      context = MiniRacer::Context.new(timeout: 200)
      begin
        context.eval_await("new Promise(() => {})")
        raise "expected termination"
      rescue MiniRacer::ScriptTerminatedError
      end
      raise "context unusable after termination" unless context.eval("1 + 1") == 2
    RUBY
  end

  def test_eval_await_module
    assert_single_threaded_script <<~'RUBY'
      context = MiniRacer::Context.new(timeout: 200)
      exports = context.eval_await("export const a = await Promise.resolve(42)", module: true)
      raise "bad exports: #{exports}" unless exports == { "a" => 42 }

      begin
        context.eval_await("await new Promise(() => {})", module: true)
        raise "expected termination"
      rescue MiniRacer::ScriptTerminatedError
      end
      raise "context unusable after termination" unless context.eval("1 + 1") == 2
    RUBY
  end

  def test_nested_javascript_ruby_javascript_call
    assert_single_threaded_script <<~'RUBY'
      context = MiniRacer::Context.new
      context.eval("function js_add(a, b) { return a + b }")
      context.attach("ruby_calls_js", proc { context.call("js_add", 20, 22) })
      raise "bad nested callback result" unless context.eval("ruby_calls_js()") == 42
    RUBY
  end

  def test_recursive_javascript_ruby_callback_ping_pong
    assert_single_threaded_script <<~'RUBY'
      context = MiniRacer::Context.new
      context.attach("ruby_recurse", proc { |n|
        n <= 0 ? "done" : context.call("js_recurse", n - 1)
      })
      context.eval(<<~JS)
        function js_recurse(n) {
          if (n <= 0) return "done";
          return ruby_recurse(n);
        }
      JS
      raise "bad recursive callback result" unless context.call("js_recurse", 10) == "done"
    RUBY
  end

  def test_ruby_callback_exception_propagates
    assert_single_threaded_script <<~'RUBY'
      context = MiniRacer::Context.new
      context.attach("boom", proc { raise "ruby boom" })

      begin
        context.eval("boom()")
        raise "expected callback exception"
      rescue RuntimeError => e
        raise "wrong exception: #{e.class}: #{e.message}" unless e.message.include?("ruby boom")
      end
    RUBY
  end

  def test_dispose_after_runner_started
    assert_single_threaded_script <<~'RUBY'
      context = MiniRacer::Context.new
      raise "bad eval" unless context.eval("1 + 1") == 2
      context.dispose

      begin
        context.eval("1 + 1")
        raise "expected disposed error"
      rescue MiniRacer::ContextDisposedError
      end

      context = nil
      GC.start
    RUBY
  end

  def test_multiple_contexts_and_dispose_one
    assert_single_threaded_script <<~'RUBY'
      a = MiniRacer::Context.new
      b = MiniRacer::Context.new

      a.eval("var x = 1")
      b.eval("var x = 2")

      raise "bad context a" unless a.eval("x") == 1
      raise "bad context b" unless b.eval("x") == 2

      a.dispose
      raise "context b broke after disposing a" unless b.eval("x + 40") == 42
    RUBY
  end

  def test_busy_eval_thread_does_not_block_process_exit
    assert_single_threaded_script <<~'RUBY'
      Thread.report_on_exception = false
      Thread.new do
        sleep 3
        warn "process timed out"
        exit! 99
      end

      context = MiniRacer::Context.new
      Thread.new { context.eval("while (true) {}") }
      sleep 0.1
      # Fall off the end. Ruby will interrupt the eval thread during VM shutdown.
    RUBY
  end

  def test_thread_kill_interrupts_busy_eval
    assert_single_threaded_script <<~'RUBY'
      Thread.report_on_exception = false
      context = MiniRacer::Context.new
      thread = Thread.new { context.eval("while (true) {}") }
      sleep 0.1
      thread.kill
      raise "thread did not stop" unless thread.join(3)
      raise "context should still be usable" unless context.eval("1 + 1") == 2
    RUBY
  end

  def test_thread_raise_interrupts_busy_eval
    assert_single_threaded_script <<~'RUBY'
      Thread.report_on_exception = false
      context = MiniRacer::Context.new
      thread = Thread.new do
        begin
          context.eval("while (true) {}")
          raise "expected interrupt"
        rescue RuntimeError => e
          raise unless e.message == "interrupt"
        end
      end
      sleep 0.1
      thread.raise RuntimeError, "interrupt"
      raise "thread did not stop" unless thread.join(3)
      raise "context should still be usable" unless context.eval("1 + 1") == 2
    RUBY
  end

  def test_thread_kill_waiting_thread_does_not_terminate_active_eval
    assert_single_threaded_script <<~'RUBY'
      Thread.report_on_exception = false
      context = MiniRacer::Context.new
      terminated = false
      active = Thread.new do
        begin
          context.eval("while (true) {}")
        rescue MiniRacer::ScriptTerminatedError
          terminated = true
        end
      end
      sleep 0.1

      waiter = Thread.new { context.eval("1 + 1") rescue nil }
      sleep 0.1
      waiter.kill
      sleep 0.2
      raise "killing waiter terminated active eval" if terminated

      context.stop
      raise "active thread did not stop" unless active.join(3)
      raise "waiting thread did not stop" unless waiter.join(3)
    RUBY
  end

  def test_dispose_interrupts_busy_eval_from_another_thread
    assert_single_threaded_script <<~'RUBY'
      Thread.report_on_exception = false
      context = MiniRacer::Context.new
      thread = Thread.new do
        begin
          context.eval("while (true) {}")
        rescue MiniRacer::ScriptTerminatedError, MiniRacer::ContextDisposedError
        end
      end
      sleep 0.1
      context.dispose
      raise "thread did not stop" unless thread.join(3)
    RUBY
  end

  def test_dispose_from_callback_raises_instead_of_hanging
    assert_single_threaded_script <<~'RUBY'
      context = MiniRacer::Context.new
      context.attach("dispose_self", proc do
        begin
          context.dispose
          "disposed"
        rescue MiniRacer::RuntimeError => e
          raise unless e.message.include?("busy") || e.message.include?("resource")
          "busy"
        end
      end)

      raise "bad callback result" unless context.eval("dispose_self()") == "busy"
      raise "context should still be usable" unless context.eval("1 + 1") == 2
    RUBY
  end

  def test_dispose_while_callback_is_running
    assert_single_threaded_script <<~'RUBY'
      Thread.report_on_exception = false
      started_r, started_w = IO.pipe
      release_r, release_w = IO.pipe
      context = MiniRacer::Context.new
      context.attach("block", proc do
        started_w.write("x")
        started_w.flush
        release_r.read(1)
        42
      end)

      eval_thread = Thread.new do
        begin
          context.eval("block()")
        rescue MiniRacer::RuntimeError, MiniRacer::ContextDisposedError
        end
      end
      started_r.read(1)

      dispose_thread = Thread.new { context.dispose }
      sleep 0.1
      release_w.write("x")
      release_w.flush

      raise "eval thread did not finish" unless eval_thread.join(3)
      raise "dispose thread did not finish" unless dispose_thread.join(3)
    RUBY
  end

  def test_concurrent_dispose
    assert_single_threaded_script <<~'RUBY'
      10.times do
        context = MiniRacer::Context.new
        context.eval("1 + 1")
        threads = 8.times.map { Thread.new { context.dispose } }
        threads.each { |thread| thread.join(5) or exit!(1) }
      end
    RUBY
  end

  def test_interrupt_and_dispose_during_eval
    assert_single_threaded_script <<~'RUBY'
      Thread.report_on_exception = false
      20.times do
        context = MiniRacer::Context.new
        thread = Thread.new { context.eval("while (true) {}") }
        sleep 0.001
        thread.raise("interrupt")
        disposer = Thread.new { context.dispose }
        disposer.join(5) or exit!(1)
        begin
          thread.join(5) or exit!(1)
        rescue MiniRacer::ContextDisposedError, RuntimeError
        end
      end
    RUBY
  end

  def test_fork_after_runner_started_and_idle
    assert_single_threaded_script <<~'RUBY'
      exit 0 unless Process.respond_to?(:fork)

      context = MiniRacer::Context.new
      context.eval("var answer = 41")
      context.eval("answer += 1") # starts a runner and exercises the post-dispatch path

      pid = fork do
        Thread.new do
          sleep 3
          warn "child timed out"
          exit! 99
        end

        exit!(context.eval("answer") == 42 ? 0 : 1)
      end
      _, status = Process.wait2(pid)
      raise "child failed with status #{status.inspect}" unless status.success?
    RUBY
  end

  def test_fork_child_normal_exit_after_using_inherited_context
    assert_single_threaded_script <<~'RUBY'
      exit 0 unless Process.respond_to?(:fork)

      context = MiniRacer::Context.new
      context.eval("var answer = 41")
      context.eval("answer += 1")

      pid = fork do
        Thread.new do
          sleep 3
          warn "child timed out"
          exit! 99
        end

        raise "bad child eval" unless context.eval("answer") == 42
        context.dispose
        # Intentionally fall off the end instead of exit!: this exercises
        # normal child-process finalizers for an inherited context.
      end
      _, status = Process.wait2(pid)
      raise "child failed with status #{status.inspect}" unless status.success?
    RUBY
  end

  def test_fork_child_gc_after_non_idle_inherited_context
    assert_single_threaded_script <<~'RUBY'
      exit 0 unless Process.respond_to?(:fork)

      started_r, started_w = IO.pipe
      release_r, release_w = IO.pipe
      context = MiniRacer::Context.new
      context.attach("block", proc do
        started_w.write("x")
        started_w.flush
        release_r.read(1)
        42
      end)

      worker = Thread.new do
        raise "bad callback result" unless context.eval("block()") == 42
      end
      started_r.read(1)

      pid = fork do
        Thread.new do
          sleep 3
          warn "child timed out"
          exit! 99
        end

        context = nil
        GC.start
        GC.compact if GC.respond_to?(:compact)
        exit! 0
      end
      _, status = Process.wait2(pid)
      raise "child failed with status #{status.inspect}" unless status.success?

      release_w.write("x")
      release_w.flush
      raise "worker did not finish" unless worker.join(3)
    RUBY
  end

  def test_non_idle_inherited_context_raises_fork_error
    assert_single_threaded_script <<~'RUBY'
      exit 0 unless Process.respond_to?(:fork)

      started_r, started_w = IO.pipe
      release_r, release_w = IO.pipe
      context = MiniRacer::Context.new
      context.attach("block", proc do
        started_w.write("x")
        started_w.flush
        release_r.read(1)
        42
      end)

      worker = Thread.new { context.eval("block()") }
      started_r.read(1)

      pid = fork do
        Thread.new do
          sleep 3
          warn "child timed out"
          exit! 99
        end

        begin
          context.eval("1 + 1")
          exit! 1
        rescue MiniRacer::ForkError => e
          exit!(e.message.include?("was not quiescent at fork") ? 0 : 2)
        end
      end
      _, status = Process.wait2(pid)
      raise "child failed with status #{status.inspect}" unless status.success?

      release_w.write("x")
      release_w.flush
      raise "parent worker did not finish" unless worker.join(3)
      raise "parent context broke" unless context.eval("1 + 1") == 2
    RUBY
  end

  def test_non_idle_inherited_context_cannot_be_stopped_or_disposed
    assert_single_threaded_script <<~'RUBY'
      exit 0 unless Process.respond_to?(:fork)

      started = Queue.new
      release = Queue.new
      context = MiniRacer::Context.new
      context.attach("block", proc { started << 1; release.pop })
      worker = Thread.new { context.eval("block()") }
      started.pop

      %i[stop dispose].each do |method|
        pid = fork do
          Thread.new do
            sleep 3
            warn "child timed out"
            exit! 99
          end

          begin
            context.public_send(method)
            exit! 1
          rescue MiniRacer::ForkError
            # this must not count as an active operation
            MiniRacer.pause(timeout: 1) {}
            exit! 0
          end
        end
        _, status = Process.wait2(pid)
        raise "#{method} child failed with #{status.inspect}" unless status.success?
      end

      release << 42
      raise "parent worker failed" unless worker.value == 42
    RUBY
  end

  def test_fork_after_low_memory_notification
    assert_single_threaded_script <<~'RUBY'
      exit 0 unless Process.respond_to?(:fork)

      context = MiniRacer::Context.new
      context.eval("var answer = 41")
      context.eval("answer += 1")
      context.low_memory_notification
      Process.warmup if Process.respond_to?(:warmup)

      pid = fork do
        Thread.new do
          sleep 3
          warn "child timed out"
          exit! 99
        end

        exit!(context.eval("answer") == 42 ? 0 : 1)
      end
      _, status = Process.wait2(pid)
      raise "child failed with status #{status.inspect}" unless status.success?
    RUBY
  end

  def test_max_memory_counts_external_buffers
    assert_single_threaded_script <<~'RUBY'
      context = MiniRacer::Context.new(max_memory: 10_000_000)

      begin
        context.eval("new Uint8Array(20_000_000)")
        raise "expected RangeError for oversized buffer"
      rescue MiniRacer::RuntimeError => e
        raise "unexpected error: #{e.message}" unless e.message.include?("RangeError")
      end

      n = context.eval(<<~JS)
        let n = 0;
        for (let i = 0; i < 50; i++) {
          const a = new Uint8Array(4_000_000);
          a[0] = 1;
          n += a[0];
        }
        n;
      JS
      raise "churn failed: #{n}" unless n == 50

      begin
        context.eval(<<~JS)
          const buffers = [];
          for (let i = 0; i < 4; i++) {
            buffers.push(new Uint8Array(4_000_000).fill(1));
          }
          buffers.length;
        JS
        raise "expected V8OutOfMemoryError"
      rescue MiniRacer::V8OutOfMemoryError
      end

      sab_ctx = MiniRacer::Context.new(max_memory: 10_000_000)
      begin
        sab_ctx.eval(<<~JS)
          (function() {
            const buffers = [];
            for (let i = 0; i < 20; i++) {
              buffers.push(new Uint8Array(new SharedArrayBuffer(4_000_000)).fill(1));
            }
            return buffers.length;
          })()
        JS
        raise "expected V8OutOfMemoryError for SharedArrayBuffer"
      rescue MiniRacer::V8OutOfMemoryError
      end

      if Process.respond_to?(:fork)
        pid = fork do
          Thread.new do
            sleep 3
            warn "child timed out"
            exit! 99
          end

          exit!(sab_ctx.eval("1 + 1") == 2 ? 0 : 1)
        end
        _, status = Process.wait2(pid)
        raise "fork after OOM failed: #{status.inspect}" unless status.success?
      end
      sab_ctx.dispose
    RUBY
  end

  def test_contexts_work_on_threads_older_than_v8
    # V8 write-protects JIT code with memory protection keys on CPUs that have
    # them. Threads don't have access to it if they started before V8 did.
    assert_single_threaded_script <<~'RUBY'
      jobs = Queue.new
      results = Queue.new
      old_thread = Thread.new { while (job = jobs.pop); results << job.call; end }
      Thread.pass until old_thread.status == "sleep"

      compile = <<~JS
        function f(n) {
          const a = [];
          for (let i = 0; i < n; i++) a.push({ x: i, s: "k" + i });
          return a.length;
        }
        for (let i = 0; i < 200; i++) f(5000);
        f(42);
      JS
      contexts = Thread.new do
        Array.new(2) { MiniRacer::Context.new }.each { |c| c.eval(compile) }
      end.value
      unused = Thread.new { MiniRacer::Context.new }.value

      # the runner thread of |unused| starts here, as a child of the old thread
      jobs << proc { unused.eval(compile) }
      raise "bad eval" unless results.pop == 42
      jobs << proc { contexts[0].low_memory_notification; contexts[0].eval("f(42)") }
      raise "bad eval" unless results.pop == 42

      # the main thread is older too, and frees the contexts when it exits
      contexts.each(&:dispose)
    RUBY
  end

  def test_interrupt_before_javascript_starts
    assert_single_threaded_script <<~'RUBY'
      200.times do |i|
        context = MiniRacer::Context.new
        thread = Thread.new { context.eval("while (true) {}") }
        Thread.pass until thread.status == "sleep" || i.odd?
        thread.kill
        unless thread.join(5)
          warn "thread #{i} did not stop"
          exit! 1 # exit would wait for it
        end
        raise "context #{i} is unusable" unless context.eval("1 + 1") == 2
        context.dispose
      end
    RUBY
  end

  def test_stop_before_javascript_starts
    assert_single_threaded_script <<~'RUBY'
      context = MiniRacer::Context.new
      context.stop
      thread = Thread.new do
        context.eval("while (true) {}")
      rescue MiniRacer::ScriptTerminatedError
        :stopped
      end
      unless thread.join(5)
        warn "stop was ignored"
        exit! 1 # exit would wait for the thread
      end
      raise "bad result: #{thread.value}" unless thread.value == :stopped
      raise "context is unusable" unless context.eval("1 + 1") == 2
    RUBY
  end

  def test_fork_child_can_create_new_context_after_parent_initialization
    assert_single_threaded_script <<~'RUBY'
      exit 0 unless Process.respond_to?(:fork)

      parent_context = MiniRacer::Context.new
      parent_context.eval("var answer = 42")

      pid = fork do
        Thread.new do
          sleep 3
          warn "child timed out"
          exit! 99
        end

        begin
          child_context = MiniRacer::Context.new
          exit!(child_context.eval("6 * 7") == 42 ? 0 : 1)
        rescue MiniRacer::ForkError => e
          warn "single-threaded child was incorrectly rejected: #{e.message}"
          exit! 2
        end
      end
      _, status = Process.wait2(pid)
      raise "child failed with status #{status.inspect}" unless status.success?
      raise "parent context broke" unless parent_context.eval("answer") == 42
    RUBY
  end

  def test_fork_hook_pauses_and_recovers_child
    assert_single_threaded_script <<~'RUBY'
      exit 0 unless Process.respond_to?(:fork)

      MiniRacer.install_fork_hooks!(timeout: 1)

      context = MiniRacer::Context.new
      context.eval("var answer = 41")
      context.eval("answer += 1")

      pid = fork do
        Thread.new do
          sleep 3
          warn "child timed out"
          exit! 99
        end

        exit!(context.eval("answer") == 42 ? 0 : 1)
      end
      _, status = Process.wait2(pid)
      raise "child failed with status #{status.inspect}" unless status.success?
      raise "parent context broke" unless context.eval("answer") == 42
    RUBY
  end

  def test_manual_pause_resume_around_fork
    assert_single_threaded_script <<~'RUBY'
      exit 0 unless Process.respond_to?(:fork)

      context = MiniRacer::Context.new
      context.eval("var answer = 41")
      context.eval("answer += 1")

      MiniRacer.pause(timeout: 1)
      begin
        pid = fork do
          Thread.new do
            sleep 3
            warn "child timed out"
            exit! 99
          end

          MiniRacer.resume
          exit!(context.eval("answer") == 42 ? 0 : 1)
        end
      ensure
        MiniRacer.resume
      end

      _, status = Process.wait2(pid)
      raise "child failed with status #{status.inspect}" unless status.success?
      raise "parent context broke" unless context.eval("answer") == 42
    RUBY
  end

  def test_fork_hook_times_out_instead_of_forking_while_busy
    assert_single_threaded_script <<~'RUBY'
      exit 0 unless Process.respond_to?(:fork)

      MiniRacer.install_fork_hooks!(timeout: 0.05)

      started_r, started_w = IO.pipe
      release_r, release_w = IO.pipe
      context = MiniRacer::Context.new
      context.attach("block", proc do
        started_w.write("x")
        started_w.flush
        release_r.read(1)
        42
      end)

      worker = Thread.new { context.eval("block()") }
      started_r.read(1)

      begin
        fork { exit! 88 }
        raise "expected pause timeout"
      rescue MiniRacer::PauseTimeoutError
      end

      release_w.write("x")
      release_w.flush
      raise "worker did not finish" unless worker.join(3)
      raise "context should still be usable" unless context.eval("1 + 1") == 2
    RUBY
  end

  def test_fork_hook_rejects_fork_from_active_callback
    assert_single_threaded_script <<~'RUBY'
      exit 0 unless Process.respond_to?(:fork)

      MiniRacer.install_fork_hooks!(timeout: 1)

      context = MiniRacer::Context.new
      context.attach("try_fork", proc do
        begin
          fork { exit! 88 }
          "forked"
        rescue MiniRacer::RuntimeError => e
          raise unless e.message.include?("cannot pause")
          "rejected"
        end
      end)

      raise "fork was not rejected" unless context.eval("try_fork()") == "rejected"
      raise "context should still be usable" unless context.eval("1 + 1") == 2
    RUBY
  end
end
