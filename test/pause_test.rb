# frozen_string_literal: true

require "test_helper"
require "timeout"

class MiniRacerPauseTest < Minitest::Test
  def setup
    unless MiniRacer.respond_to?(:pause)
      skip "MiniRacer.pause is only implemented for CRuby"
    end
    @context = MiniRacer::Context.new
    @started = Queue.new
    @release = Queue.new
    @context.attach(
      "block",
      proc do
        @started << true
        @release.pop
      end
    )
  end

  # Runs JavaScript in another thread, which ends after @release gets a value.
  def busy_thread(script = "block()")
    thread = Thread.new { @context.eval(script) }
    @started.pop
    thread
  end

  def assert_not_paused
    assert_equal 2, Timeout.timeout(5) { MiniRacer::Context.new.eval("1 + 1") }
    assert MiniRacer.pause(timeout: 5) { true }
  end

  def test_pause_blocks_other_threads
    other = MiniRacer::Context.new
    threads = nil
    result =
      MiniRacer.pause(timeout: 1) do
        # nested, and this thread can still use MiniRacer and create Contexts
        MiniRacer.pause(timeout: 1) do
          assert_equal 2, @context.eval("1 + 1")
          c = MiniRacer::Context.new
          assert_equal 3, c.eval("1 + 2")
          c.dispose
        end
        threads = [
          Thread.new { @context.eval("20 + 22") },
          Thread.new { other.dispose },
          Thread.new do
            c = MiniRacer::Context.new
            val = c.eval("2 + 3")
            c.dispose
            val
          end,
          Thread.new { MiniRacer::Snapshot.new("var s = 1").size > 0 }
        ]
        sleep 0.1
        assert threads.all?(&:alive?), "operations did not wait"
        :result
      end
    assert_equal :result, result
    assert_equal [42, nil, 5, true], threads.map(&:value)
  end

  def test_exception_ends_the_pause
    assert_raises(ArgumentError) { MiniRacer.pause { raise ArgumentError } }
    assert_not_paused
  end

  def test_only_one_thread_pauses_at_a_time
    MiniRacer.pause do
      Thread
        .new do
          assert_raises(MiniRacer::PauseTimeoutError) do
            MiniRacer.pause(timeout: 0.05) { flunk "did not wait" }
          end
        end
        .join
      assert Thread.new { @context.eval("1") }.join(0.05).nil?
    end
    assert_not_paused
  end

  def test_pause_times_out
    worker = busy_thread
    [0, 0.05].each do |timeout|
      assert_raises(MiniRacer::PauseTimeoutError) do
        MiniRacer.pause(timeout: timeout) { flunk "did not wait" }
      end
    end
    assert_equal 2, MiniRacer::Context.new.eval("1 + 1")
    @release << 42
    assert_equal 42, worker.value
  end

  def test_pause_lets_callbacks_use_mini_racer
    nested =
      proc do
        other = MiniRacer::Context.new
        result = other.eval("20 + 22") + @context.eval("1")
        other.dispose
        result
      end
    @context.attach("nested", nested)
    worker = busy_thread("block(); nested()")
    pauser = Thread.new { MiniRacer.pause(timeout: 5) { true } }
    sleep 0.1
    assert pauser.alive?, "pause did not wait"
    @release << true
    assert_equal 43, worker.value
    pauser.value # raises if it timed out
  end

  def test_pause_inside_callback_raises
    @context.attach("pause", proc { MiniRacer.pause { flunk "paused" } })
    error = assert_raises(MiniRacer::RuntimeError) { @context.eval("pause()") }
    assert_includes error.message, "cannot pause"
    assert_not_paused
  end

  def test_pause_after_operations_that_end_early
    @context.attach("jump", proc { throw :done, 42 })
    @context.attach("kill", proc { Thread.current.kill })
    @context.attach("fail", proc { raise ArgumentError, "boom" })
    @context.attach("dispose", proc { @context.dispose })

    assert_equal 42, catch(:done) { @context.eval("jump()") }
    assert Thread.new { @context.eval("kill()") }.join(5)
    assert_raises(ArgumentError) { @context.eval("fail()") }
    assert_raises(MiniRacer::RuntimeError) { @context.eval("dispose()") }
    assert_raises(Timeout::Error) do
      Timeout.timeout(0.05) { @context.eval("while (true) {}") }
    end
    @context.dispose
    assert_raises(MiniRacer::ContextDisposedError) { @context.eval("1") }

    assert_not_paused
  end

  def test_interrupts_end_the_wait_for_operations
    worker = busy_thread
    assert_raises(Timeout::Error) do
      Timeout.timeout(0.05) { MiniRacer.pause { flunk "did not wait" } }
    end
    pauser = Thread.new { MiniRacer.pause { flunk "did not wait" } }
    sleep 0.05
    pauser.kill
    assert pauser.join(5)
    assert_equal 2, Timeout.timeout(5) { MiniRacer::Context.new.eval("1 + 1") }
    @release << 42
    assert_equal 42, worker.value
    assert_not_paused
  end

  def test_interrupts_end_the_wait_for_a_pause
    MiniRacer.pause do
      [
        proc { @context.eval("1") },
        proc { @context.dispose },
        proc { MiniRacer::Context.new }
      ].each do |operation|
        Thread
          .new do
            assert_raises(Timeout::Error) { Timeout.timeout(0.05, &operation) }
          end
          .join
      end
    end
    assert_equal 2, @context.eval("1 + 1")
    assert_not_paused
  end

  def test_signal_handler_can_use_mini_racer_while_pause_waits
    worker = busy_thread
    result = nil
    other = MiniRacer::Context.new
    previous = Signal.trap("USR1") { result = other.eval("6 * 7") }
    sender =
      Thread.new do
        sleep 0.05
        Process.kill("USR1", Process.pid)
        sleep 0.005 until result
        @release << true
      end
    assert MiniRacer.pause(timeout: 10) { true }
    assert_equal 42, result
    [sender, worker].each(&:join)
  ensure
    Signal.trap("USR1", previous) if previous
  end

  def test_dispose_stops_the_script_that_a_pause_waits_for
    worker =
      Thread.new do
        @context.eval("block(); while (true) {}")
      rescue MiniRacer::Error => e
        e
      end
    @release << true
    @started.pop

    pauser = Thread.new { MiniRacer.pause(timeout: 10) { true } }
    sleep 0.1
    assert pauser.alive?, "pause did not wait"
    disposer = Thread.new { @context.dispose }
    assert pauser.join(5), "dispose and pause wait for each other"
    assert pauser.value
    assert disposer.join(5)
    assert_kind_of MiniRacer::Error, worker.value
  end

  def test_invalid_arguments
    [-1, Float::NAN].each do |timeout|
      assert_raises(ArgumentError) do
        MiniRacer.pause(timeout: timeout) { flunk }
      end
      assert_raises(ArgumentError) do
        MiniRacer.install_fork_hooks!(timeout: timeout)
      end
    end
    assert_raises(TypeError) { MiniRacer.pause(timeout: "5") { flunk } }
    ["5", false].each do |timeout|
      assert_raises(ArgumentError) do
        MiniRacer.install_fork_hooks!(timeout: timeout)
      end
    end
    assert_raises(LocalJumpError) { MiniRacer.pause }
    assert_not_paused
  end

  def test_pause_gets_past_a_callback_of_an_ended_thread
    @context.attach("suspend", proc { Fiber.yield })
    fiber =
      Thread
        .new { Fiber.new { @context.eval("suspend()") }.tap(&:resume) }
        .value
    assert_not_paused
    assert fiber.alive?
    assert_equal 2, @context.eval("1 + 1")
  end
end
