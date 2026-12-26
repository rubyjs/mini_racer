# frozen_string_literal: true

require "test_helper"
require_relative "support/thread_wait"
require "timeout"

class MiniRacerPauseTest < Minitest::Test
  include ThreadWait

  def setup
    unless MiniRacer.respond_to?(:pause)
      skip "MiniRacer.pause is only implemented for CRuby"
    end
    @context = MiniRacer::Context.new
    @threads = []
    @started = Queue.new
    @release = Queue.new
    @context.attach(
      "block",
      proc do
        @started << true
        @release.pop(timeout: WAIT_TIMEOUT) ||
          raise("callback was not released")
      end
    )
  end

  def teardown
    @release << true if @release
    @threads&.each { |thread| thread.kill if thread.alive? }
  end

  private def start_thread(&block)
    Thread.new(&block).tap { |thread| @threads << thread }
  end

  private def thread_value(thread)
    assert thread.join(WAIT_TIMEOUT), "thread did not finish"
    thread.value
  end

  # A normal V8 call can also report "sleep". Observe the thread-list check
  # in the closed gate so a short-lived native call cannot masquerade as waiting.
  private def start_gate_waiter(&operation)
    waiting = Queue.new
    thread =
      start_thread do
        trace =
          TracePoint.new(:c_call) do |event|
            if event.self.equal?(Thread) && event.method_id == :list
              waiting << true
              trace.disable
            end
          end
        trace.enable(target_thread: Thread.current, &operation)
      end
    assert waiting.pop(timeout: WAIT_TIMEOUT),
           "operation did not reach the closed gate"
    thread
  end

  # Runs JavaScript in another thread, which ends after @release gets a value.
  private def busy_thread(script = "block()")
    thread = start_thread { @context.eval(script) }
    assert @started.pop(timeout: WAIT_TIMEOUT), "callback did not start"
    thread
  end

  private def assert_not_paused
    assert_equal 2,
                 Timeout.timeout(WAIT_TIMEOUT) {
                   MiniRacer::Context.new.eval("1 + 1")
                 }
    assert MiniRacer.pause(timeout: WAIT_TIMEOUT) { true }
  end

  def test_pause_blocks_other_threads
    other = MiniRacer::Context.new
    threads = nil
    result =
      MiniRacer.pause(timeout: WAIT_TIMEOUT) do
        # nested, and this thread can still use MiniRacer and create Contexts
        MiniRacer.pause(timeout: WAIT_TIMEOUT) do
          assert_equal 2, @context.eval("1 + 1")
          c = MiniRacer::Context.new
          assert_equal 3, c.eval("1 + 2")
          c.dispose
        end
        threads = [
          start_gate_waiter { @context.eval("20 + 22") },
          start_gate_waiter { other.dispose },
          start_gate_waiter do
            c = MiniRacer::Context.new
            val = c.eval("2 + 3")
            c.dispose
            val
          end,
          start_gate_waiter { MiniRacer::Snapshot.new("var s = 1").size > 0 }
        ]
        :result
      end
    assert_equal :result, result
    results = threads.map { |thread| thread_value(thread) }
    assert_equal [42, nil, 5, true], results
  end

  def test_exception_ends_the_pause
    assert_raises(ArgumentError) { MiniRacer.pause { raise ArgumentError } }
    assert_not_paused
  end

  def test_only_one_thread_pauses_at_a_time
    waiter = nil
    MiniRacer.pause do
      contender =
        start_thread do
          assert_raises(MiniRacer::PauseTimeoutError) do
            MiniRacer.pause(timeout: 0.05) { flunk "did not wait" }
          end
        end
      thread_value(contender)
      waiter = start_gate_waiter { @context.eval("1") }
    end
    assert_equal 1, thread_value(waiter)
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
    assert_equal 42, thread_value(worker)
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
    pauser = start_thread { MiniRacer.pause(timeout: WAIT_TIMEOUT) { true } }
    wait_for_block(pauser, "pause")
    @release << true
    assert_equal 43, thread_value(worker)
    assert thread_value(pauser)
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
    assert_nil thread_value(start_thread { @context.eval("kill()") })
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
    pauser =
      start_thread do
        assert_raises(Timeout::Error) do
          MiniRacer.pause { flunk "did not wait" }
        end
      end
    wait_for_block(pauser, "pause")
    pauser.raise(Timeout::Error)
    thread_value(pauser)

    pauser = start_thread { MiniRacer.pause { flunk "did not wait" } }
    wait_for_block(pauser, "pause")
    pauser.kill
    assert_nil thread_value(pauser)
    assert_equal 2,
                 Timeout.timeout(WAIT_TIMEOUT) {
                   MiniRacer::Context.new.eval("1 + 1")
                 }
    @release << 42
    assert_equal 42, thread_value(worker)
    assert_not_paused
  end

  def test_interrupts_end_the_wait_for_a_pause
    MiniRacer.pause do
      [
        proc { @context.eval("1") },
        proc { @context.dispose },
        proc { MiniRacer::Context.new }
      ].each do |operation|
        waiter = start_gate_waiter { assert_raises(Timeout::Error, &operation) }
        waiter.raise(Timeout::Error)
        thread_value(waiter)
      end
    end
    assert_equal 2, @context.eval("1 + 1")
    assert_not_paused
  end

  def test_signal_handler_can_use_mini_racer_while_pause_waits
    worker = busy_thread
    result = nil
    other = MiniRacer::Context.new
    handled_r, handled_w = IO.pipe
    previous =
      Signal.trap("USR1") do
        result = other.eval("6 * 7")
        handled_w.write_nonblock(".")
      end
    pausing_thread = Thread.current
    sender =
      start_thread do
        wait_for_block(pausing_thread, "pause")
        Process.kill("USR1", Process.pid)
        assert handled_r.wait_readable(WAIT_TIMEOUT), "USR1 was not handled"
        @release << true
      end
    assert MiniRacer.pause(timeout: WAIT_TIMEOUT) { true }
    assert_equal 42, result
    [sender, worker].each { |thread| thread_value(thread) }
  ensure
    sender&.kill if sender&.alive?
    Signal.trap("USR1", previous) if previous
    handled_r&.close
    handled_w&.close
  end

  def test_dispose_stops_the_script_that_a_pause_waits_for
    worker =
      start_thread do
        @context.eval("block(); while (true) {}")
      rescue MiniRacer::Error => e
        e
      end
    assert @started.pop(timeout: WAIT_TIMEOUT), "callback did not start"
    @release << true
    wait_for_block(worker, "eval")

    pauser = start_thread { MiniRacer.pause(timeout: WAIT_TIMEOUT) { true } }
    wait_for_block(pauser, "pause")
    disposer = start_thread { @context.dispose }
    assert thread_value(pauser)
    assert_nil thread_value(disposer)
    assert_kind_of MiniRacer::Error, thread_value(worker)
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
      thread_value(
        start_thread { Fiber.new { @context.eval("suspend()") }.tap(&:resume) }
      )
    assert_not_paused
    assert fiber.alive?
    assert_equal 2, @context.eval("1 + 1")
  end
end
