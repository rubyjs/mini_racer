# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "open3"
require "fileutils"

class MiniRacerNativeRacesTest < Minitest::Test
  def test_late_watchdog_does_not_terminate_next_js_entry
    run_fixture(<<~'RUBY')
      context = MiniRacer::Context.new(timeout: 60_000)
      context.eval("var probe = { set callback(fn) { fn(1 + 1); } };")
      # Each call gets a fresh full deadline, after both success and expiration.
      2.times { abort unless context.eval_with_late_timeout("6 * 7") == 42 }
      result = nil
      context.attach("probe.callback", ->(n) { result = n })
      abort "setter did not run" unless result == 2
      abort "stale termination" unless context.eval("1 + 1") == 2
      context.dispose
    RUBY
  end

  def test_timeout_that_passes_in_a_callback_or_signal_handler
    run_fixture(<<~'RUBY')
      context = MiniRacer::Context.new(timeout: 60_000)
      def expect_timeout(context, source)
        context.eval(source)
        abort "expected termination: #{source}"
      rescue MiniRacer::ScriptTerminatedError
      end

      nested = false
      context.attach("callback", proc do
        context.pass_deadline
        expect_timeout(context, "1")
        nested = true
        1
      end)
      expect_timeout(context, "callback()")
      abort "callback did not finish" unless nested
      abort "stale termination" unless context.eval("1 + 1") == 2

      started = Queue.new
      context.attach("ready", -> { started << true; nil })
      trap(:USR1) { context.pass_deadline }
      sender = Thread.new do
        started.pop
        wait_for_block(Thread.main, "eval")
        Process.kill(:USR1, Process.pid)
      end
      expect_timeout(context, "ready(); while (true) {}")
      sender.value
      abort "stale termination" unless context.eval("1 + 1") == 2
      context.dispose
    RUBY
  end

  def test_signal_trap_cannot_take_the_outer_evals_reply
    run_fixture(<<~'RUBY')
      context = MiniRacer::Context.new
      trap(:USR1) do
        context.release_reply
        Thread.pass until context.reply_ready?
        # A nested eval must not get the outer result, nor may heap_stats
        # try to interpret that Array as a Hash.
        [-> { context.eval("'trap'") }, -> { context.heap_stats }].each do |call|
          begin
            call.call
            abort "trap entered a busy context"
          rescue MiniRacer::RuntimeError => e
            raise unless e.message == "context is busy running JavaScript"
          end
        end
      end
      context.hold_next_reply(true)
      abort unless context.eval("'done'") == "done"
      context.dispose
    RUBY
  end

  def test_ruby_timeout_does_not_leave_stale_termination
    run_fixture(<<~'RUBY')
      require "timeout"
      context = MiniRacer::Context.new
      context.hold_next_reply(false)
      context.release_on_interrupt
      main = Thread.current
      interrupter = Thread.new do
        Thread.pass until context.reply_blocked?
        # Exercise rb_nogvl's unblock function after eval has finished but
        # before the adapter can hand the result back to the waiting thread.
        main.raise(Timeout::Error)
      end
      begin
        context.eval("1 + 1")
        abort "lost interrupt"
      rescue Timeout::Error
      end
      interrupter.value
      abort "stale termination" unless context.eval("2 + 2") == 4
      context.dispose
    RUBY
  end

  def test_interrupt_is_raised_while_decoding_the_first_string
    # First use of each encoding can load a converter. Interrupts in that
    # path used to be lost or abort the process.
    %w[abc é 你].each { |string| run_fixture(<<~RUBY) }
        require "timeout"
        context = MiniRacer::Context.new
        context.hold_next_reply(false)
        main = Thread.current
        interrupter = Thread.new { context.interrupt_at_reply(main, Timeout::Error) }
        begin
          context.eval("'#{string}'")
          abort "lost interrupt"
        rescue Timeout::Error
        end
        interrupter.value
        abort "stale termination" unless context.eval("'#{string}'") == "#{string}"
        context.dispose
      RUBY
  end

  def test_stop_after_reply_does_not_terminate_next_call
    [nil, 60_000].each { |timeout| run_fixture(<<~RUBY) }
        context = MiniRacer::Context.new(timeout: #{timeout.inspect})
        context.hold_next_reply(false)
        stopper = Thread.new do
          Thread.pass until context.reply_blocked?
          context.stop
          context.release_reply
        end
        abort "unexpected eval result" unless context.eval("6 * 7") == 42
        stopper.value
        abort "late stop leaked to next eval" unless context.eval("1 + 1") == 2
        context.dispose
      RUBY
  end

  def test_stop_before_v8_runs_terminates_active_call
    run_fixture(<<~'RUBY')
      context = MiniRacer::Context.new
      context.eval("var ran = false")
      context.hold_before_next_eval
      stopper = Thread.new do
        Thread.pass until context.pre_eval_blocked?
        context.stop
        context.release_pre_eval
      end
      begin
        context.eval("ran = true; while (true) {}")
        abort "expected ScriptTerminatedError"
      rescue MiniRacer::ScriptTerminatedError
      end
      stopper.value
      abort "JavaScript ran despite stop before entry" if context.eval("ran")
      abort "stale termination" unless context.eval("1 + 1") == 2
      context.dispose
    RUBY
  end

  def self.fixture_dir
    @fixture_dir ||=
      begin
        dir = Dir.mktmpdir
        Minitest.after_run { FileUtils.remove_entry(dir) }
        src = File.expand_path("../ext/mini_racer_extension", __dir__)
        FileUtils.cp(Dir[File.join(src, "*.{c,h}")], dir)
        FileUtils.cp(File.join(__dir__, "support/native_races.c"), dir)
        build = <<~'RUBY'
          require "mkmf"
          $srcs = ["native_races.c"]
          $CFLAGS << " -fno-strict-aliasing"
          create_makefile "native_races"
        RUBY
        [
          [RbConfig.ruby, "-e", build],
          [ENV.fetch("MAKE", "make")]
        ].each do |args|
          out, status = Open3.capture2e(*args, chdir: dir)
          raise "#{status}: #{out}" unless status.success?
        end
        dir
      end
  end

  private

  def run_fixture(script)
    skip "V8 only" unless RUBY_ENGINE == "ruby"
    entry = $LOADED_FEATURES.find { |path| path.end_with?("/mini_racer.rb") }
    engine =
      Dir[
        File.join(File.dirname(entry), "mini_racer/engine/libmini_racer_v8.*")
      ].fetch(0)
    setup = <<~RUBY
      require #{File.expand_path("support/thread_wait", __dir__).inspect}
      include ThreadWait
      require_relative "native_races"
      MiniRacer.send(:__load_engine, *ARGV.take(3))
      MiniRacer::Platform.set_flags!(:single_threaded) if ARGV.last == "single"
    RUBY
    dir = self.class.fixture_dir
    File.write(File.join(dir, "run.rb"), setup + script)
    %w[default single].each do |mode|
      run_in(
        dir,
        RbConfig.ruby,
        "run.rb",
        engine,
        MiniRacer::V8_BUILD_ID,
        MiniRacer::V8_VERSION,
        mode
      )
    end
  end

  def run_in(dir, *args)
    # A deadlock inside the fixture can prevent Ruby threads from running.
    log = File.join(dir, "child.log")
    pid =
      Process.spawn(*args, :chdir => dir, %i[out err] => log, :rlimit_core => 0)
    waiter = Process.detach(pid)
    unless waiter.join(30)
      begin
        Process.kill("KILL", pid)
      rescue Errno::ESRCH
        # The child exited as the timeout elapsed.
      end
      waiter.join
      flunk "#{args.last} fixture hung: #{File.read(log)}"
    end
    assert waiter.value.success?,
           "#{args.last} #{waiter.value}: #{File.read(log)}"
  end
end
