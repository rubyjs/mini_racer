# frozen_string_literal: true

require "open3"
require "rbconfig"
require "tempfile"
require "test_helper"

class MiniRacerForkSafetyTest < Minitest::Test
  def assert_fork_script(script, single_threaded: false)
    skip "fork safety tests are only for CRuby" unless RUBY_ENGINE == "ruby"
    skip "fork is not available" unless Process.respond_to?(:fork)

    file = Tempfile.new(%w[mini_racer_fork_safety .rb])
    file.write(<<~RUBY)
      $LOAD_PATH.unshift #{File.expand_path("../lib", __dir__).inspect}
      require "mini_racer"

      def exit_after(seconds, name)
        Thread.new { sleep seconds; warn "\#{name} timed out"; exit! 98 }
      end

      # The child has to return from the block, and then to exit normally.
      def assert_child
        pid = fork do
          exit_after(5, "child")
          yield
        end
        _, status = Process.wait2(pid)
        raise "child failed with \#{status.inspect}" unless status.success?
      end

      def assert_equal(expected, actual)
        raise "expected \#{expected.inspect}, got \#{actual.inspect}" unless expected == actual
      end

      def assert_raises(error, message = "")
        yield
      rescue error => e
        raise unless e.message.include?(message)
      else
        raise "expected \#{error}"
      end

      exit_after(20, "script")
      #{"MiniRacer::Platform.set_flags!(:single_threaded)" if single_threaded}
      #{script}
    RUBY
    file.close

    stdout, stderr, status = Open3.capture3(RbConfig.ruby, file.path)
    assert status.success?, <<~MSG
      fork safety script failed with status #{status.exitstatus}
      stdout:
      #{stdout}
      stderr:
      #{stderr}
    MSG
    stderr
  ensure
    file&.unlink
  end

  def test_child_cannot_use_an_inherited_default_platform
    assert_fork_script <<~'RUBY'
      context = MiniRacer::Context.new
      context.eval("var answer = 42")

      assert_child do
        [
          -> { context.eval("answer") },
          -> { context.stop },
          -> { MiniRacer::Context.new },
          -> { MiniRacer::Snapshot.new }
        ].each do |operation|
          assert_raises(MiniRacer::ForkError, ":single_threaded", &operation)
        end
        assert_raises(MiniRacer::PlatformAlreadyInitialized) do
          MiniRacer::Platform.set_flags!(:single_threaded)
        end
        context.dispose
        assert_raises(MiniRacer::ContextDisposedError) { context.eval("answer") }
      end
      assert_equal 42, context.eval("answer")
    RUBY
  end

  def test_child_can_free_an_inherited_default_context
    assert_fork_script <<~'RUBY'
      require "weakref"

      context = MiniRacer::Context.new
      context.eval("1 + 1")
      weak_context = WeakRef.new(context)

      assert_child do
        context = nil
        5.times { GC.start if weak_context.weakref_alive? }
        raise "context was not freed" if weak_context.weakref_alive?
      end
    RUBY
  end

  def test_child_can_initialize_the_default_platform
    assert_fork_script <<~'RUBY'
      assert_child { assert_equal 42, MiniRacer::Context.new.eval("6 * 7") }
    RUBY
  end

  # V8 initializes without releasing the GVL, so a fork can't happen meanwhile.
  def test_fork_while_another_thread_initializes_v8
    [false, true].each do |single_threaded|
      5.times do |i|
        assert_fork_script <<~RUBY, single_threaded: single_threaded
          thread = Thread.new { MiniRacer::Context.new.eval("6 * 7") }
          sleep #{i} / 2000.0
          assert_child do
            assert_equal 42, MiniRacer::Context.new.eval("6 * 7")
          rescue MiniRacer::ForkError
            raise if #{single_threaded}
          end
          assert_equal 42, thread.value
        RUBY
      end
    end
  end

  def test_fork_hooks_warn_about_the_default_platform
    stderr = assert_fork_script <<~'RUBY'
      MiniRacer.install_fork_hooks!
      MiniRacer::Context.new
      assert_child do
        assert_raises(MiniRacer::ForkError) { MiniRacer::Context.new }
      end
    RUBY
    assert_includes stderr, "set_flags!(:single_threaded)"
  end

  def test_fork_hooks_warning_uses_logger
    stderr = assert_fork_script <<~'RUBY'
      require "stringio"
      assert_equal Kernel, MiniRacer.logger
      captured = StringIO.new
      $stderr = captured
      MiniRacer.install_fork_hooks!
      warning = captured.string.chomp
      $stderr = STDERR
      raise "missing warning" unless warning.include?("set_flags!(:single_threaded)")

      warnings = []
      MiniRacer.logger = Object.new
      MiniRacer.logger.define_singleton_method(:warn) { |message| warnings << message }
      MiniRacer.install_fork_hooks!
      MiniRacer.logger = nil
      MiniRacer.install_fork_hooks!
      assert_equal [warning], warnings
    RUBY
    assert_empty stderr
  end

  def test_fork_hooks_make_single_threaded_contexts_usable
    stderr = assert_fork_script <<~'RUBY', single_threaded: true
      MiniRacer.install_fork_hooks!
      MiniRacer.install_fork_hooks!(timeout: 5)

      contexts = Array.new(4) { MiniRacer::Context.new }
      contexts.each { |context| context.eval("var n = 42") }
      stop = false
      threads = contexts.map do |context|
        Thread.new { context.eval("for (let i = 0; i < 1e4; i++); n") until stop }
      end
      20.times do
        assert_child do
          contexts.each { |context| assert_equal 42, context.eval("n") }
          assert_equal 42, MiniRacer::Context.new.eval("6 * 7")
          # the child doesn't inherit the pause, and can fork too
          assert_child { assert_equal 42, contexts[0].eval("n") }
        end
      end
      stop = true
      threads.each(&:value)
    RUBY
    assert_empty stderr
  end

  def test_fork_hooks_do_not_fork_while_a_context_is_in_use
    assert_fork_script <<~'RUBY', single_threaded: true
      MiniRacer.install_fork_hooks!(timeout: 0.05)

      started = Queue.new
      release = Queue.new
      context = MiniRacer::Context.new
      context.attach("block", proc { started << 1; release.pop })
      context.attach("try_fork", proc { fork { exit! 1 } })

      worker = Thread.new { context.eval("block()") }
      started.pop
      assert_raises(MiniRacer::PauseTimeoutError) { fork { exit! 1 } }
      release << 42
      assert_equal 42, worker.value

      assert_raises(MiniRacer::RuntimeError, "cannot pause") { context.eval("try_fork()") }
      assert_child { assert_equal 2, context.eval("1 + 1") }
    RUBY
  end

  def test_child_cannot_use_a_single_threaded_context_that_was_in_use
    assert_fork_script <<~'RUBY', single_threaded: true

      started = Queue.new
      release = Queue.new
      context = MiniRacer::Context.new
      context.attach("block", proc { started << 1; release.pop })
      worker = Thread.new { context.eval("block()") }
      started.pop

      assert_child do
        assert_raises(MiniRacer::ForkError, "in use") { context.eval("1 + 1") }
        assert_raises(MiniRacer::ForkError, "in use") { context.stop }
        assert_raises(MiniRacer::ForkError, "in use") { context.dispose }
        assert_equal 42, MiniRacer::Context.new.eval("6 * 7")
        # the operation of the parent's thread doesn't count here
        MiniRacer.pause(timeout: 0) {}
      end

      release << 42
      assert_equal 42, worker.value
    RUBY
  end

  def test_fork_inside_a_callback_without_hooks
    assert_fork_script <<~'RUBY', single_threaded: true
      context = MiniRacer::Context.new
      context.attach("fork_child", proc do
        assert_child do
          MiniRacer.pause(timeout: 0) {}
          assert_equal 42, MiniRacer::Context.new.eval("6 * 7")
        end
        true
      end)
      assert_equal true, context.eval("fork_child()")
      MiniRacer.pause(timeout: 0) {}
    RUBY
  end

  def test_child_returning_from_callback_after_plain_fork_raises_fork_error
    [false, true].each do |single_threaded|
      assert_fork_script <<~'RUBY', single_threaded: single_threaded
        context = MiniRacer::Context.new
        child_pid = nil
        context.attach("fork_here", proc do
          child_pid = fork
          if child_pid.nil?
            exit_after(5, "child")
            "from child"
          else
            "from parent"
          end
        end)

        begin
          result = context.eval("fork_here()")
          raise "child returned from parent call: #{result.inspect}" if child_pid.nil?
          assert_equal "from parent", result
          _, status = Process.wait2(child_pid)
          raise "child failed with #{status.inspect}" unless status.success?
        rescue MiniRacer::ForkError
          raise unless child_pid.nil?
          exit 0
        end
      RUBY
    end
  end

  def test_child_resuming_suspended_fiber_raises_fork_error
    [false, true].each do |single_threaded|
      assert_fork_script <<~'RUBY', single_threaded: single_threaded
        context = MiniRacer::Context.new
        context.attach("yield_here", proc { Fiber.yield; "done" })
        fiber = Fiber.new { context.eval("yield_here()") }
        fiber.resume

        assert_child do
          assert_raises(MiniRacer::ForkError) { fiber.resume }
        end

        assert_equal "done", fiber.resume
      RUBY
    end
  end

  def test_child_exit_and_exception_in_callback_propagate_after_fork
    [false, true].each do |single_threaded|
      assert_fork_script <<~'RUBY', single_threaded: single_threaded
        context = MiniRacer::Context.new

        child_pid = nil
        context.attach("exit_child", proc do
          child_pid = fork
          if child_pid.nil?
            exit_after(5, "exit child")
            exit 7
          end
          "parent_exit"
        end)
        assert_equal "parent_exit", context.eval("exit_child()")
        _, status = Process.wait2(child_pid)
        assert_equal 7, status.exitstatus

        my_error = Class.new(StandardError)
        exc_pid = nil
        context.attach("raise_child", proc do
          exc_pid = fork
          if exc_pid.nil?
            exit_after(5, "raise child")
            raise my_error, "from child callback"
          end
          "parent_raise"
        end)

        begin
          result = context.eval("raise_child()")
          raise "child did not raise" if exc_pid.nil?
          assert_equal "parent_raise", result
          _, status = Process.wait2(exc_pid)
          raise "raise child failed with #{status.inspect}" unless status.success?
        rescue my_error => e
          raise unless exc_pid.nil? && e.message == "from child callback"
          exit 0
        end
      RUBY
    end
  end

  def test_signal_handler_forking_while_js_runs_raises_fork_error_in_child
    [false, true].each do |single_threaded|
      assert_fork_script <<~'RUBY', single_threaded: single_threaded
        context = MiniRacer::Context.new
        started = Queue.new
        context.attach("ready", proc { started << true; nil })
        parent_pid = Process.pid
        child_pid = nil
        trap(:USR1) do
          child_pid = fork
          exit_after(5, "signal child") if child_pid.nil?
        end
        Thread.new do
          started.pop
          sleep 0.05
          Process.kill(:USR1, parent_pid)
        end

        begin
          result = context.eval("ready(); const t = Date.now(); while (Date.now() - t < 400); 'parent_ok'")
          if Process.pid != parent_pid
            raise "child returned from parent eval: #{result.inspect}"
          end
          assert_equal "parent_ok", result
          sleep 0.01 until child_pid || Process.pid != parent_pid
          exit 0 if Process.pid != parent_pid # late signal forked after eval returned
          _, status = Process.wait2(child_pid)
          raise "signal child failed with #{status.inspect}" unless status.success?
        rescue MiniRacer::ForkError
          raise if Process.pid == parent_pid
          exit 0
        end
      RUBY
    end
  end
end
