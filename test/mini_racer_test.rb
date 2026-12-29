# frozen_string_literal: true

require "securerandom"
require "date"
require "open3"
require "rbconfig"
require "tempfile"
require "test_helper"

class MiniRacerTest < Minitest::Test
  # see `test_platform_set_flags_works` below
  MiniRacer::Platform.set_flags! :use_strict

  # --stress_snapshot works around a bogus debug assert in V8
  # that terminates the process with the following error:
  #
  # Fatal error in ../deps/v8/src/heap/read-only-spaces.cc, line 70
  # Check failed: read_only_blob_checksum_ == snapshot_checksum (<unprintable> vs. 1099685679).
  MiniRacer::Platform.set_flags! :stress_snapshot

  def run_ruby_script(script, timeout: 30)
    file = Tempfile.new(%w[mini_racer_test .rb])
    file.write(<<~RUBY)
      $LOAD_PATH.unshift #{File.expand_path("../lib", __dir__).inspect}
      require "mini_racer"
      require #{File.expand_path("support/thread_wait", __dir__).inspect}
      include ThreadWait

      #{script}
    RUBY
    file.close

    stdout = Tempfile.new(%w[mini_racer_test_stdout .log])
    stderr = Tempfile.new(%w[mini_racer_test_stderr .log])
    pid = nil
    pid =
      Process.spawn(
        RbConfig.ruby,
        file.path,
        out: stdout.path,
        err: stderr.path
      )
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    status = nil
    loop do
      _, status = Process.waitpid2(pid, Process::WNOHANG)
      break if status

      if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        begin
          Process.kill("KILL", pid)
        rescue Errno::ESRCH
          nil # already exited
        end
        begin
          Process.waitpid(pid)
        rescue Errno::ECHILD
          nil # already reaped
        end
        status = :timeout
        break
      end
      sleep 0.01
    end

    stdout.rewind
    stderr.rewind
    [stdout.read, stderr.read, status]
  ensure
    if pid && status.nil?
      begin
        Process.kill("KILL", pid)
      rescue Errno::ESRCH
        nil # already exited
      end
      begin
        Process.waitpid(pid)
      rescue Errno::ECHILD
        nil # already reaped
      end
    end
    file&.unlink
    stdout&.close!
    stderr&.close!
  end

  def assert_ruby_script(script, timeout: 30)
    stdout, stderr, status = run_ruby_script(script, timeout: timeout)
    assert status.is_a?(Process::Status) && status.success?, <<~MSG
      script failed with #{status.is_a?(Process::Status) ? "status #{status.exitstatus}" : status}
      stdout:
      #{stdout}
      stderr:
      #{stderr}
    MSG
  end

  def test_random_numbers_differ_between_contexts
    numbers = Array.new(5) { MiniRacer::Context.new.eval("Math.random()") }
    assert_equal numbers.uniq, numbers
  end

  def test_locale_mx
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not have all js timezone by default"
    end
    val =
      MiniRacer::Context.new.eval(
        "new Date('April 28 2021').toLocaleDateString('es-MX');"
      )
    assert_equal "28/4/2021", val
  end

  def test_locale_us
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not have all js timezone by default"
    end
    val =
      MiniRacer::Context.new.eval(
        "new Date('April 28 2021').toLocaleDateString('en-US');"
      )
    assert_equal "4/28/2021", val
  end

  def test_locale_fr
    # TODO: this causes a segfault on Linux

    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not have all js timezone by default"
    end
    val =
      MiniRacer::Context.new.eval(
        "new Date('April 28 2021').toLocaleDateString('fr-FR');"
      )
    assert_equal "28/04/2021", val
  end

  def test_segfault
    skip "running this test is very slow"
    # 5000.times do
    #   GC.start
    #   context = MiniRacer::Context.new(timeout: 5)
    #   context.attach("echo", proc{|msg| msg.to_sym.to_s})
    #   assert_raises(MiniRacer::EvalError) do
    #     context.eval("while(true) echo('foo');")
    #   end
    # end
  end

  def test_that_it_has_a_version_number
    refute_nil ::MiniRacer::VERSION
  end

  def test_types
    context = MiniRacer::Context.new
    assert_equal 2, context.eval("2")
    assert_equal "two", context.eval('"two"')
    assert_equal 2.1, context.eval("2.1")
    assert_equal true, context.eval("true")
    assert_equal false, context.eval("false")
    assert_nil context.eval("null")
    assert_nil context.eval("undefined")
  end

  def test_compile_nil_context
    context = MiniRacer::Context.new
    assert_raises(TypeError) { assert_equal 2, context.eval(nil) }
  end

  def test_array
    context = MiniRacer::Context.new
    assert_equal [1, "two"], context.eval('[1,"two"]')
  end

  def test_object
    context = MiniRacer::Context.new
    # remember JavaScript is quirky {"1" : 1} magically turns to {1: 1} cause magic
    assert_equal(
      { "1" => 2, "two" => "two" },
      context.eval('var a={"1" : 2, "two" : "two"}; a')
    )
  end

  def test_it_returns_runtime_error
    context = MiniRacer::Context.new
    exp = nil

    begin
      context.eval("var foo=function(){boom;}; foo()")
    rescue => e
      exp = e
    end

    assert_equal MiniRacer::RuntimeError, exp.class

    assert_match(/boom/, exp.message)
    assert_match(/foo/, exp.backtrace[0])
    assert_match(/mini_racer/, exp.backtrace[2])

    # context should not be dead
    assert_equal 2, context.eval("1+1")
  end

  def test_multiline_runtime_error_preserves_message_and_backtrace
    context = MiniRacer::Context.new
    message = "first\n    at not a frame\nthird\x00line\n"
    context.eval("function fail() { throw new Error(#{message.dump}); }")

    error = assert_raises(MiniRacer::RuntimeError) { context.call("fail") }

    assert_equal "Error: #{message}", error.message
    refute(error.backtrace.any? { |frame| frame.include?("not a frame") })
    assert(error.backtrace.any? { |frame| frame.include?("fail") })
    assert_equal 2, context.eval("1 + 1")
  ensure
    context&.dispose
  end

  def test_multiline_thrown_string_preserves_message
    context = MiniRacer::Context.new
    error =
      assert_raises(MiniRacer::RuntimeError) do
        context.eval('throw "first\\nsecond"')
      end

    assert_equal "first\nsecond", error.message
  ensure
    context&.dispose
  end

  def test_error_formatting_does_not_call_overridden_to_string
    skip "V8-specific error formatting" if RUBY_ENGINE == "truffleruby"

    context = MiniRacer::Context.new
    error = assert_raises(MiniRacer::RuntimeError) { context.eval(<<~JS) }
        var error = new Error("first\\nsecond");
        error.toString = () => { throw new Error("must not be called"); };
        throw error;
      JS

    assert_equal "Error: first\nsecond", error.message
    assert_equal 2, context.eval("1 + 1")
  ensure
    context&.dispose
  end

  def test_captured_error_object_preserves_multiline_message
    skip "V8-specific stack capture" if RUBY_ENGINE == "truffleruby"

    context = MiniRacer::Context.new
    error = assert_raises(MiniRacer::RuntimeError) { context.eval(<<~JS) }
        var error = { name: "CustomError", message: "first\\nsecond" };
        Error.captureStackTrace(error);
        throw error;
      JS

    assert_equal "CustomError: first\nsecond", error.message
    refute(error.backtrace.any? { |frame| frame.include?("second") })
  ensure
    context&.dispose
  end

  def test_custom_error_name_and_stack_headers_keep_legacy_formatting
    skip "V8-specific stack header formatting" if RUBY_ENGINE == "truffleruby"

    context = MiniRacer::Context.new
    [
      [
        'var error = new Error("boom"); Object.defineProperty(error, "name", { get() { return "CustomError"; } }); throw error;',
        "CustomError: boom"
      ],
      [
        'var error = new Error("boom"); error.stack = "Error: boom (extra)\\n    at custom"; throw error;',
        "Error: boom (extra)"
      ]
    ].each do |source, message|
      error = assert_raises(MiniRacer::RuntimeError) { context.eval(source) }
      assert_equal message, error.message
      refute(error.backtrace.any? { |frame| frame.include?(message) })
    end
  ensure
    context&.dispose
  end

  def test_truffleruby_translation_keeps_message_separate_from_frames
    skip "TruffleRuby-specific translation" unless RUBY_ENGINE == "truffleruby"

    location =
      Struct
        .new(:path, :source_location) do
          def to_s
            "script.js:1:7:in boom"
          end
        end
        .new("script.js", Struct.new(:language).new("js"))
    error_class =
      Class.new(StandardError) do
        define_method(:backtrace_locations) { [location] }
      end
    context = MiniRacer::Context.allocate
    error =
      assert_raises(MiniRacer::RuntimeError) do
        context.send(
          :translate_js_error,
          error_class.new("Error: first\nsecond")
        )
      end

    assert_equal "Error: first\nsecond", error.message
    assert_equal "JavaScript at script.js:1:7:in boom", error.backtrace.first
  end

  def test_it_can_stop
    assert_ruby_script <<~'RUBY'
      context = MiniRacer::Context.new
      ready = Queue.new
      context.attach("ready", -> { ready << true; nil })
      stopper = Thread.new { ready.pop; context.stop }
      begin
        context.eval("ready(); while (true) {}")
        abort "expected termination"
      rescue MiniRacer::ScriptTerminatedError => e
        raise unless e.message.match?(/terminated/i)
      end
      stopper.value
    RUBY
  end

  def test_it_can_timeout_during_serialization
    assert_ruby_script <<~'RUBY'
      context = MiniRacer::Context.new(timeout: 500)
      begin
        context.eval("var a = {get a(){ while (true) {} }}; a")
        abort "expected termination during serialization"
      rescue MiniRacer::ScriptTerminatedError
      end
    RUBY
  end

  def test_it_can_automatically_time_out_context
    assert_ruby_script <<~'RUBY'
      context = MiniRacer::Context.new(timeout: 100)
      begin
        context.eval("while (true) {}")
        abort "expected termination"
      rescue MiniRacer::ScriptTerminatedError
      end
    RUBY
  end

  def test_ruby_interrupt_during_nested_callback_does_not_poison_context
    skip "Signal/UBF behavior is CRuby-specific" unless RUBY_ENGINE == "ruby"

    assert_ruby_script <<~'RUBY'
      require "timeout"

      context = MiniRacer::Context.new
      ready = Queue.new
      context.attach("ready", -> { ready << true; nil })
      context.attach("nested", -> { context.eval("ready(); while (true) {}") })
      worker = Thread.new do
        context.eval("nested()")
        abort "expected an interrupt"
      rescue Timeout::Error
        :interrupted
      end
      ready.pop
      wait_for_block(worker, "eval")
      worker.raise(Timeout::Error)
      abort "interrupt was lost" unless worker.value == :interrupted
      abort "context unusable" unless context.eval("1 + 1") == 2
    RUBY
  end

  def test_ruby_signal_handler_does_not_terminate_running_javascript
    assert_signal_does_not_terminate_javascript(nested: false)
  end

  def test_ruby_signal_handler_during_nested_callback_does_not_terminate_javascript
    assert_signal_does_not_terminate_javascript(nested: true)
  end

  private def assert_signal_does_not_terminate_javascript(nested:)
    skip "Signal/UBF behavior is CRuby-specific" unless RUBY_ENGINE == "ruby"

    assert_ruby_script <<~RUBY
      require #{File.expand_path("support/signal_during_eval", __dir__).inspect}
      include SignalDuringEval
      context = MiniRacer::Context.new
      handled_usr1 = false
      sender = signal_during_eval(context) { handled_usr1 = true }
      source = WAIT_FOR_SIGNAL + "42;"
      if #{nested}
        context.attach("nested", -> { context.eval(source) })
        result = context.eval("nested()")
      else
        result = context.eval(source)
      end

      sender.value
      raise "USR1 handler did not run" unless handled_usr1
      raise "bad eval result: \#{result.inspect}" unless result == 42
    RUBY
  end

  def test_returns_javascript_function
    context = MiniRacer::Context.new
    assert_same MiniRacer::JavaScriptFunction,
                context.eval("var a = function(){}; a").class
  end

  def test_it_handles_malformed_js
    context = MiniRacer::Context.new
    assert_raises MiniRacer::ParseError do
      context.eval("I am not JavaScript {")
    end
  end

  def test_it_handles_malformed_js_with_backtrace
    context = MiniRacer::Context.new
    assert_raises MiniRacer::ParseError do
      begin
        context.eval("var i;\ni=2;\nI am not JavaScript {")
      rescue => e
        # I <parse error> am not
        assert_match(/3:2/, e.message)
        raise
      end
    end
  end

  def test_it_remembers_stuff_in_context
    context = MiniRacer::Context.new
    context.eval("var x = function(){return 22;}")
    assert_equal 22, context.eval("x()")
  end

  def test_can_attach_functions
    context = MiniRacer::Context.new
    context.eval "var adder"
    context.attach("adder", proc { |a, b| a + b })
    assert_equal 3, context.eval("adder(1,2)")
  end

  def test_saved_callback_survives_replacement_gc_and_reentrant_call
    skip "CRuby callback handles only" unless RUBY_ENGINE == "ruby"

    assert_ruby_script <<~'RUBY'
      context = MiniRacer::Context.new
      context.attach("callback", ->(*args) { context.call("collectArgs", *args) })
      context.eval(<<~JS)
        function collectArgs(...args) { return args; }
        const saved = callback;
      JS
      context.attach("callback", -> { "replacement" })
      GC.start
      context.low_memory_notification
      result = context.eval("[saved(...Array.from({length: 128}, (_, i) => i)), callback()]")
      abort "wrong callback or arguments: #{result.inspect}" unless result == [(0...128).to_a, "replacement"]
      context.dispose
    RUBY
  end

  def test_uninitialized_context_rejects_calls_without_starting_v8
    skip "CRuby context lifecycle only" unless RUBY_ENGINE == "ruby"

    assert_ruby_script <<~'RUBY'
      context = MiniRacer::Context.allocate
      [-> { context.eval("1") }, -> { context.stop },
       -> { context.attach("test", -> {}) }].each do |operation|
        operation.call
        abort "accepted an uninitialized context"
      rescue MiniRacer::Error => error
        raise unless error.message.include?("uninitialized context")
      end
      context.dispose
      begin
        context.send(:initialize)
        abort "reinitialized a disposed context"
      rescue MiniRacer::ContextDisposedError
      end
    RUBY
  end

  def test_es6_arrow_functions
    context = MiniRacer::Context.new
    assert_equal 42, context.eval("var adder=(x,y)=>x+y; adder(21,21);")
  end

  def test_concurrent_access
    context = MiniRacer::Context.new
    context.eval("var counter=0; var plus=()=>counter++;")

    (1..10).map { Thread.new { context.eval("plus()") } }.each(&:join)

    assert_equal 10, context.eval("counter")
  end

  class FooError < StandardError
  end

  def test_attached_exceptions
    context = MiniRacer::Context.new
    context.attach("adder", proc { raise FooError, "I like foos" })
    assert_raises do
      begin
        context.eval("adder()")
      rescue => e
        assert_equal FooError, e.class
        assert_match(/I like foos/, e.message)
        # TODO backtrace splicing so js frames are injected
        raise
      end
    end
  end

  def test_nested_eval_does_not_clear_outer_callback_exception
    context = MiniRacer::Context.new
    context.attach("boom", proc { raise ArgumentError, "mine" })
    context.attach("nested", proc { context.eval("1") })

    error =
      assert_raises(ArgumentError) do
        context.eval("try { boom() } catch (e) { nested(); throw e }")
      end
    assert_equal "mine", error.message
  end

  def test_attached_exception_with_nul_message_does_not_deadlock_context
    assert_ruby_script <<~'RUBY'
      NUL_PAYLOAD = "boom(\"a" + 0.chr + "b\")"

      def assert_reusable(context, label)
        thread = Thread.new { context.eval("40 + 2") }
        unless thread.join(10)
          warn "#{label} reuse eval blocked"
          exit!(10)
        end

        result = thread.value
        unless result == 42
          warn "#{label} reuse eval returned #{result.inspect}"
          exit!(11)
        end
      end

      context = MiniRacer::Context.new
      context.attach("boom", proc { |x| raise(ArgumentError, x) })
      begin
        context.eval(NUL_PAYLOAD)
        warn "expected same-thread callback exception"
        exit!(12)
      rescue ArgumentError => e
        unless e.message == "a\x00b"
          warn "same-thread wrong exception message: #{e.message.inspect}"
          exit!(13)
        end
      end
      assert_reusable(context, "same-thread")

      context = MiniRacer::Context.new
      context.attach("boom", proc { |x| raise(ArgumentError, x) })
      poison = Thread.new do
        begin
          context.eval(NUL_PAYLOAD)
          ["no exception", nil]
        rescue => e
          [e.class.name, e.message]
        end
      end

      unless poison.join(10)
        warn "cross-thread poison eval blocked"
        exit!(14)
      end

      unless poison.value == ["ArgumentError", "a\x00b"]
        warn "cross-thread wrong exception: #{poison.value.inspect}"
        exit!(15)
      end
      assert_reusable(context, "cross-thread")
    RUBY
  end

  def test_javascript_exception_with_nul_message_preserves_message
    context = MiniRacer::Context.new

    error =
      assert_raises(MiniRacer::RuntimeError) do
        context.eval("throw new Error('a\\0b')")
      end

    assert_equal "Error: a\x00b", error.message
    assert_equal 42, context.eval("40 + 2")
  end

  def test_snapshot_exception_with_nul_message_preserves_message
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not yet implement snapshots"
    end

    error =
      assert_raises(MiniRacer::SnapshotError) do
        MiniRacer::Snapshot.new("throw new Error('a\\0b')")
      end

    assert_equal "Uncaught Error: a\x00b", error.message
  end

  def test_function_names_with_nul_bytes_are_not_truncated
    context = MiniRacer::Context.new

    context.attach("with_nul\x00suffix", proc { "attached" })
    assert_equal "undefined", context.eval("typeof globalThis.with_nul")
    assert_equal "attached",
                 context.eval("globalThis['with_nul\\u0000suffix']()")

    context.eval(
      "globalThis['call_nul\\u0000suffix'] = function() { return 'called'; }"
    )
    assert_equal "called", context.call("call_nul\x00suffix")
  end

  def test_attached_on_object
    context = MiniRacer::Context.new
    context.eval "var minion"
    context.attach("minion.speak", proc { "banana" })
    assert_equal "banana", context.eval("minion.speak()")
  end

  def test_attached_on_nested_object
    context = MiniRacer::Context.new
    context.eval "var minion"
    context.attach("minion.kevin.speak", proc { "banana" })
    assert_equal "banana", context.eval("minion.kevin.speak()")
  end

  def test_return_arrays
    context = MiniRacer::Context.new
    context.eval "var nose"
    context.attach("nose.type", proc { ["banana", ["nose"]] })
    assert_equal ["banana", ["nose"]], context.eval("nose.type()")
  end

  def test_return_hash
    context = MiniRacer::Context.new
    context.attach(
      "test",
      proc { { :banana => :nose, "inner" => { 42 => 42 } } }
    )
    assert_equal(
      { "banana" => "nose", "inner" => { "42" => 42 } },
      context.eval("test()")
    )
  end

  def test_date_nan
    context = MiniRacer::Context.new
    assert_raises(RangeError) { context.eval("new Date(NaN)") } # should not crash process
  end

  def test_return_date
    context = MiniRacer::Context.new
    test_time = Time.new
    test_datetime = test_time.to_datetime
    context.attach("test", proc { test_time })
    context.attach("test_datetime", proc { test_datetime })

    # check that marshalling to JS creates a date object (getTime())
    assert_equal(
      (test_time.tv_sec * 1000) + (test_time.tv_usec / 1000),
      context.eval("var result = test(); result.getTime();").to_i
    )

    # check that marshalling to RB creates a Time object
    result = context.eval("test()")
    assert_equal(test_time.class, result.class)
    assert_equal(test_time.tv_sec, result.tv_sec)

    # check that no precision is lost in the marshalling (js only stores milliseconds)
    assert_equal(
      (test_time.tv_usec / 1000.0).floor,
      (result.tv_usec / 1000.0).floor
    )

    # check that DateTime gets marshalled to js date and back out as rb Time
    result = context.eval("test_datetime()")
    assert_equal(test_time.class, result.class)
    assert_equal(test_time.tv_sec, result.tv_sec)
    assert_equal(
      (test_time.tv_usec / 1000.0).floor,
      (result.tv_usec / 1000.0).floor
    )
  end

  def test_dates_loaded_after_context_creation_are_converted
    assert_ruby_script(<<~RUBY)
      context = MiniRacer::Context.new
      require "date"
      context.eval("function isDate(value) { return value instanceof Date; }")
      abort "Date not converted" unless context.call("isDate", Date.new(2026, 1, 2))
      context.dispose
    RUBY
  end

  def test_ruby_dates_convert_directly_and_in_nested_containers
    context = MiniRacer::Context.new
    date = Date.new(2026, 1, 2)
    expected_millis = date.to_time.to_i * 1000
    context.eval(<<~JS)
      function dateInfo(value) {
        return [value instanceof Date, value.getTime()];
      }
      function nestedDateInfo(value) {
        return dateInfo(value.dates[0]);
      }
    JS

    assert_equal [true, expected_millis], context.call("dateInfo", date)
    assert_equal [true, expected_millis],
                 context.call("nestedDateInfo", { dates: [date] })
    context.attach("rubyDates", -> { { dates: [date] } })
    assert_equal [true, expected_millis],
                 context.eval("nestedDateInfo(rubyDates())")
  ensure
    context&.dispose
  end

  def test_datetime_preserves_time_offset_and_milliseconds
    context = MiniRacer::Context.new
    context.eval("function millis(value) { return value.getTime(); }")
    %w[
      2026-01-02T12:34:56.789+05:30
      2026-01-02T23:45:12.345-07:00
    ].each do |value|
      datetime = DateTime.iso8601(value)
      expected = (datetime.to_time.to_r * 1000).floor
      assert_equal expected, context.call("millis", datetime)
      context.attach("rubyDateTime", -> { datetime })
      assert_equal expected, context.eval("rubyDateTime().getTime()")
    end
  ensure
    context&.dispose
  end

  def test_date_subclasses_keep_their_previous_conversion_behavior
    context = MiniRacer::Context.new
    context.eval("function echo(value) { return value; }")
    date = Class.new(Date).new(2026, 1, 2)
    datetime = Class.new(DateTime).new(2026, 1, 2, 12, 34, 56, "+05:30")

    assert_equal "Undefined Conversion", context.call("echo", date)
    if RUBY_ENGINE == "truffleruby"
      assert_equal datetime.to_time.to_i, context.call("echo", datetime).to_i
    else
      assert_equal "Undefined Conversion", context.call("echo", datetime)
    end
  ensure
    context&.dispose
  end

  def test_datetime_missing
    date_time_backup = Object.send(:remove_const, :DateTime)

    begin
      # no exceptions should happen here, and non-datetime classes should marshall correctly still.
      context = MiniRacer::Context.new
      test_time = Time.new
      context.attach("test", proc { test_time })

      assert_equal(
        (test_time.tv_sec * 1000) + (test_time.tv_usec / 1000),
        context.eval("var result = test(); result.getTime();").to_i
      )

      result = context.eval("test()")
      assert_equal(test_time.class, result.class)
      assert_equal(test_time.tv_sec, result.tv_sec)
      assert_equal(
        (test_time.tv_usec / 1000.0).floor,
        (result.tv_usec / 1000.0).floor
      )
    ensure
      Object.const_set(:DateTime, date_time_backup)
    end
  end

  def test_return_large_number
    context = MiniRacer::Context.new
    test_num = 1_000_000_000_000_000
    context.attach("test", proc { test_num })

    assert_equal(true, context.eval("test() === 1000000000000000"))
    assert_equal(test_num, context.eval("test()"))
  end

  def test_return_int_max
    context = MiniRacer::Context.new
    test_num = (2**(31)) - 1 #last int32 number
    context.attach("test", proc { test_num })

    assert_equal(true, context.eval("test() === 2147483647"))
    assert_equal(test_num, context.eval("test()"))
  end

  def test_return_unknown
    context = MiniRacer::Context.new
    test_unknown = Random.new # unsupported T_DATA value
    context.attach("test", proc { test_unknown })
    assert_equal("Undefined Conversion", context.eval("test()"))

    # clean up and start up a new context
    context = nil # rubocop:disable Lint/UselessAssignment
    GC.start

    context = MiniRacer::Context.new
    test_unknown = Random.new # unsupported T_DATA value
    context.attach("test", proc { test_unknown })
    assert_equal("Undefined Conversion", context.eval("test()"))
  end

  def test_max_memory
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not yet implement max_memory"
    end
    context = MiniRacer::Context.new(max_memory: 200_000_000)

    assert_raises(MiniRacer::V8OutOfMemoryError) do
      context.eval(
        "let s = 1000; var a = new Array(s); a.fill(0); while(true) {s *= 1.1; let n = new Array(Math.floor(s)); n.fill(0); a = a.concat(n); };"
      )
    end
  end

  def test_max_memory_for_call
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not yet implement max_memory"
    end
    context = MiniRacer::Context.new(max_memory: 100_000_000)
    context.eval(<<~JS)
      let s;
      function memory_test() {
        var a = new Array(s);
        a.fill(0);
        while(true) {
          s *= 1.1;
          let n = new Array(Math.floor(s));
          n.fill(0);
          a = a.concat(n);
          if (s > 1000000) {
            return;
          }
        }
      }
      function set_s(val) {
        s = val;
      }
    JS
    context.call("set_s", 1000)
    assert_raises(MiniRacer::V8OutOfMemoryError) { context.call("memory_test") }
    s = context.eval("s")
    assert_operator(s, :>, 100_000)
  end

  def test_max_memory_bounds
    assert_raises(ArgumentError) do
      MiniRacer::Context.new(max_memory: -200_000_000)
    end

    assert_raises(ArgumentError) { MiniRacer::Context.new(max_memory: 2**32) }
  end

  def test_max_memory_rejects_oversized_single_buffer
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not yet implement max_memory"
    end

    context = MiniRacer::Context.new(max_memory: 10_000_000)

    [
      "new ArrayBuffer(20_000_000)",
      "new Uint8Array(20_000_000)",
      "new ArrayBuffer(0, { maxByteLength: 20_000_000 })",
      "new SharedArrayBuffer(20_000_000)"
    ].each do |expr|
      error = assert_raises(MiniRacer::RuntimeError) { context.eval(expr) }
      assert_match(/RangeError/, error.message)
    end

    assert_equal "\x01\x02\x03".b, context.eval("new Uint8Array([1, 2, 3])")
  ensure
    context&.dispose
  end

  def test_max_memory_counts_external_typed_arrays
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not yet implement max_memory"
    end

    context = MiniRacer::Context.new(max_memory: 10_000_000)
    assert_raises(MiniRacer::V8OutOfMemoryError) { context.eval(<<~JS) }
        const buffers = [];
        for (let i = 0; i < 4; i++) {
          buffers.push(new Uint8Array(4_000_000).fill(1));
        }
        buffers.length;
      JS

    # Use doubles for a 3.2 MB heap array even with pointer compression.
    # Each allocation fits on its own, but together they exceed 10 MB.
    combined = MiniRacer::Context.new(max_memory: 10_000_000)
    assert_equal 400_000,
                 combined.eval(
                   "globalThis.heapOnly = new Array(400_000).fill(1.5); globalThis.heapOnly.length"
                 )
    combined.low_memory_notification
    assert_raises(MiniRacer::V8OutOfMemoryError) do
      combined.eval("globalThis.extBuf = new Uint8Array(7_500_000).fill(1); 1")
    end

    reversed = MiniRacer::Context.new(max_memory: 10_000_000)
    assert_equal 7_500_000,
                 reversed.eval(
                   "globalThis.sab = new SharedArrayBuffer(7_500_000); globalThis.sab.byteLength"
                 )
    assert_raises(MiniRacer::V8OutOfMemoryError) do
      reversed.eval("globalThis.heap = new Array(400_000).fill(1.5); 1")
    end

    getter_ctx = MiniRacer::Context.new(max_memory: 10_000_000)
    assert_raises(MiniRacer::V8OutOfMemoryError) { getter_ctx.eval(<<~JS) }
        ({
          get size() {
            globalThis.kept = [
              new Array(400_000).fill(1.5),
              new Uint8Array(7_500_000).fill(1)
            ];
            return kept.length;
          }
        })
      JS

    heap_getter_ctx = MiniRacer::Context.new(max_memory: 10_000_000)
    assert_raises(MiniRacer::V8OutOfMemoryError) { heap_getter_ctx.eval(<<~JS) }
        ({
          get x() {
            let s = [];
            while (true) s.push("x".repeat(1000) + s.length);
          }
        })
      JS

    call_getter_ctx = MiniRacer::Context.new(max_memory: 10_000_000)
    call_getter_ctx.eval(<<~JS)
      function heapGetter() {
        return {
          get x() {
            let s = [];
            while (true) s.push("x".repeat(1000) + s.length);
          }
        };
      }
    JS
    assert_raises(MiniRacer::V8OutOfMemoryError) do
      call_getter_ctx.call("heapGetter")
    end
  ensure
    context&.dispose
    combined&.dispose
    reversed&.dispose
    getter_ctx&.dispose
    heap_getter_ctx&.dispose
    call_getter_ctx&.dispose
  end

  def test_max_memory_counts_shared_array_buffers
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not yet implement max_memory"
    end

    context = MiniRacer::Context.new(max_memory: 10_000_000)
    iterations = 0
    context.attach("tick", proc { |i| iterations = i })

    assert_raises(MiniRacer::V8OutOfMemoryError) { context.eval(<<~JS) }
        const buffers = [];
        for (let i = 1; i <= 50; i++) {
          buffers.push(new Uint8Array(new SharedArrayBuffer(4_000_000)).fill(1));
          tick(i);
        }
        buffers.length;
      JS
    assert_operator iterations, :<, 10

    iife_ctx = MiniRacer::Context.new(max_memory: 10_000_000)
    assert_raises(MiniRacer::V8OutOfMemoryError) { iife_ctx.eval(<<~JS) }
        (function() {
          const buffers = [];
          for (let i = 0; i < 20; i++) {
            buffers.push(new Uint8Array(new SharedArrayBuffer(4_000_000)).fill(1));
          }
          return buffers.length;
        })()
      JS

    churn_ctx = MiniRacer::Context.new(max_memory: 10_000_000)
    result = churn_ctx.eval(<<~JS)
      (function() {
        let n = 0;
        for (let i = 0; i < 40; i++) {
          const a = new Uint8Array(new SharedArrayBuffer(4_000_000));
          a[0] = 1;
          n += a[0];
        }
        return n;
      })()
    JS
    assert_equal 40, result

    catch_ctx = MiniRacer::Context.new(max_memory: 10_000_000)
    assert_raises(MiniRacer::V8OutOfMemoryError) { catch_ctx.eval(<<~JS) }
        const buffers = [];
        for (let i = 0; i < 6; i++) {
          try {
            buffers.push(new Uint8Array(new SharedArrayBuffer(4_000_000)).fill(1));
          } catch (e) {}
        }
        buffers.length;
      JS
  ensure
    context&.dispose
    iife_ctx&.dispose
    churn_ctx&.dispose
    catch_ctx&.dispose
  end

  def test_max_memory_external_oom_recovers_after_gc
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not yet implement max_memory"
    end

    context = MiniRacer::Context.new(max_memory: 10_000_000)
    assert_raises(MiniRacer::V8OutOfMemoryError) do
      context.eval("globalThis.kept = new SharedArrayBuffer(9_999_000); 0")
    end
    context.low_memory_notification
    assert_equal 42, context.eval("globalThis.kept = null; 42")
  ensure
    context&.dispose
  end

  def test_max_memory_counts_external_buffers_when_script_throws
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not yet implement max_memory"
    end

    context = MiniRacer::Context.new(max_memory: 10_000_000)
    reached_throw = false
    context.attach("beforeThrow", proc { reached_throw = true })

    # Single buffer fits the 10 MB allocator limit but combined heap+external
    # exceeds max_memory, so the script actually executes the throw before
    # reply()'s RUNTIME_ERROR memory check converts it to V8OutOfMemoryError.
    err = assert_raises(MiniRacer::V8OutOfMemoryError) { context.eval(<<~JS) }
          globalThis.kept = new Uint8Array(9_999_000).fill(1);
          beforeThrow();
          throw new Error("hide oom");
        JS
    assert reached_throw
    assert_equal "out of memory", err.message

    assert_nil context.eval("globalThis.kept = null")

    runtime_err = assert_raises(MiniRacer::RuntimeError) { context.eval(<<~JS) }
          (function() {
            new Uint8Array(9_999_000).fill(1);
          })();
          throw new Error("real error");
        JS
    assert_match(/real error/, runtime_err.message)
  ensure
    context&.dispose
  end

  def test_max_memory_external_oom_in_nested_callback_eval
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not yet implement max_memory"
    end

    context = MiniRacer::Context.new(max_memory: 10_000_000)
    nested_oom = false
    context.attach(
      "allocFromRuby",
      proc do
        begin
          context.eval(<<~JS)
            globalThis.kept = [
              new Uint8Array(6_000_000).fill(1),
              new Uint8Array(6_000_000).fill(1)
            ];
            globalThis.kept.length;
          JS
        rescue MiniRacer::V8OutOfMemoryError
          nested_oom = true
        end
      end
    )

    assert_raises(MiniRacer::V8OutOfMemoryError) do
      context.eval("allocFromRuby(); 42")
    end
    assert nested_oom

    assert_equal 42, context.eval("globalThis.kept = null; 42")
  ensure
    context&.dispose
  end

  def test_max_memory_allows_external_buffer_churn_within_limit
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not yet implement max_memory"
    end

    context = MiniRacer::Context.new(max_memory: 10_000_000)

    result = context.eval(<<~JS)
      let n = 0;
      for (let i = 0; i < 200; i++) {
        const a = new Uint8Array(4_000_000);
        a[0] = 1;
        n += a[0];
      }
      n;
    JS
    assert_equal 200, result

    20.times do
      assert_equal 6_000_000, context.eval("new Uint8Array(6_000_000).length")
    end
  ensure
    context&.dispose
  end

  def test_max_memory_restores_snapshot_larger_than_limit_without_aborting
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not yet implement max_memory"
    end

    snapshot = MiniRacer::Snapshot.new("var big = new Uint8Array(20_000_000)")
    context = MiniRacer::Context.new(snapshot: snapshot, max_memory: 10_000_000)

    assert_raises(MiniRacer::V8OutOfMemoryError) { context.eval("big.length") }

    heap_snapshot =
      MiniRacer::Snapshot.new("var bigHeap = new Array(4_000_000).fill(1)")
    heap_ctx =
      MiniRacer::Context.new(snapshot: heap_snapshot, max_memory: 10_000_000)
    heap_ctx.low_memory_notification
    assert_raises(MiniRacer::V8OutOfMemoryError) do
      heap_ctx.eval("bigHeap.length")
    end
  ensure
    context&.dispose
    heap_ctx&.dispose
  end

  def test_max_memory_counts_snapshot_data_once
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not yet implement max_memory"
    end

    snapshot = MiniRacer::Snapshot.new("var big = new Uint8Array(8_000_000)")
    context = MiniRacer::Context.new(snapshot: snapshot, max_memory: 10_000_000)
    assert_equal 8_000_000, context.eval("big.length")
  end

  def test_max_memory_counts_resizable_array_buffers
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not yet implement max_memory"
    end

    context = MiniRacer::Context.new(max_memory: 10_000_000)
    assert_raises(MiniRacer::V8OutOfMemoryError) { context.eval(<<~JS) }
        const buffers = [];
        for (let i = 0; i < 4; i++) {
          const ab = new ArrayBuffer(0, { maxByteLength: 4_000_000 });
          ab.resize(4_000_000);
          new Uint8Array(ab).fill(1);
          buffers.push(ab);
        }
        buffers.length;
      JS
  ensure
    context&.dispose
  end

  def test_max_memory_counts_wasm_memory
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not yet implement max_memory"
    end

    context = MiniRacer::Context.new(max_memory: 10_000_000)
    context.attach("forceGc", proc { context.low_memory_notification })
    assert_raises(MiniRacer::V8OutOfMemoryError) { context.eval(<<~JS) }
        const mem = new WebAssembly.Memory({ initial: 200 });
        forceGc();
        mem.buffer.byteLength;
      JS
  ensure
    context&.dispose
  end

  def test_max_memory_counts_wasm_growth_and_recovers_after_release
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not implement max_memory"
    end

    context = MiniRacer::Context.new(max_memory: 10_000_000)
    # Wasm pages are 64 KiB. Count committed pages, not the reserved maximum,
    # even when JavaScript never reads the memory's ArrayBuffer wrapper.
    assert_equal 42, context.eval(<<~JS)
      globalThis.mem = new WebAssembly.Memory({ initial: 64, maximum: 256 });
      42;
    JS
    assert_raises(MiniRacer::V8OutOfMemoryError) do
      context.eval("mem.grow(128)")
    end
    assert_equal 42, context.eval("globalThis.mem = null; 42")
  ensure
    context&.dispose
  end

  def test_max_memory_combines_wasm_and_shared_buffers_without_double_counting
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not implement max_memory"
    end

    context = MiniRacer::Context.new(max_memory: 10_000_000)
    # The allocator and V8 both count the fixed buffer. Only the allocator
    # counts the shared buffer, and only V8 counts the Wasm memory.
    assert_equal 5_500_000 + (32 * 65_536), context.eval(<<~JS)
      const fixed = new ArrayBuffer(5_500_000);
      const mem = new WebAssembly.Memory({ initial: 32, maximum: 64, shared: true });
      fixed.byteLength + mem.buffer.byteLength;
    JS
    assert_raises(MiniRacer::V8OutOfMemoryError) do
      context.eval("globalThis.shared = new SharedArrayBuffer(3_000_000); 42")
    end
  ensure
    context&.dispose
  end

  def test_max_memory_serializes_small_typed_array_without_crashing
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not yet implement max_memory"
    end

    context = MiniRacer::Context.new(max_memory: 1_000_000)
    assert_equal "\x01\x02\x03\x04".b,
                 context.eval("new Uint8Array([1, 2, 3, 4])")

    assert_ruby_script <<~'RUBY'
      [
        "const full = new Uint8Array(10_000_000); new Uint8Array([1, 2, 3, 4]).buffer.byteLength + full[0];",
        "const almost = new Uint8Array(9_999_998); new Uint8Array(64).buffer.byteLength + almost[0];",
        "({ get data() { globalThis.almost = new Uint8Array(9_999_998); return new Uint8Array([1, 2, 3, 4]); } })",
        "const a = []; for (let i = 0; i < 60_000; i++) a.push(new SharedArrayBuffer(256)); a.length;"
      ].each do |js|
        c = MiniRacer::Context.new(max_memory: 10_000_000)
        begin
          c.eval(js)
          raise "expected V8OutOfMemoryError for: #{js}"
        rescue MiniRacer::V8OutOfMemoryError
        ensure
          c.dispose
        end
      end
    RUBY
  ensure
    context&.dispose
  end

  module Echo
    def self.say(thing)
      thing
    end
  end

  def test_can_attach_method
    context = MiniRacer::Context.new
    context.eval "var Echo"
    context.attach("Echo.say", Echo.method(:say))
    assert_equal "hello", context.eval("Echo.say('hello')")
  end

  def test_attach_non_object
    context = MiniRacer::Context.new
    context.eval("var minion = 2")
    context.attach("minion.kevin.speak", proc { "banana" })
    assert_equal "banana", context.call("minion.kevin.speak")
  end

  def test_load
    context = MiniRacer::Context.new
    context.load(File.dirname(__FILE__) + "/file.js")
    assert_equal "world", context.eval("hello")
    assert_raises { context.load(File.dirname(__FILE__) + "/missing.js") }
  end

  def test_load_does_not_serialize_the_completion_value
    context = MiniRacer::Context.new
    Tempfile.create(%w[mini_racer_load .js]) do |file|
      file.write(<<~JS)
        var getterCalls = 0;
        var loaded = Object.defineProperty({}, "value", {
          enumerable: true,
          get() { getterCalls++; throw new Error("getter evaluated"); }
        });
        loaded // trailing comment
      JS
      file.flush

      assert_nil context.load(file.path)
      assert_equal 0, context.eval("getterCalls")
      assert_raises(MiniRacer::RuntimeError) { context.eval("loaded") }
      assert_operator context.eval("getterCalls"), :>, 0
    end
  ensure
    context&.dispose
  end

  def test_load_still_raises_script_errors
    context = MiniRacer::Context.new
    Tempfile.create(%w[mini_racer_load .js]) do |file|
      file.write('throw new Error("load failed");')
      file.flush

      error = assert_raises(MiniRacer::RuntimeError) { context.load(file.path) }
      assert_includes error.message, "load failed"
    end
  ensure
    context&.dispose
  end

  def test_contexts_can_be_safely_GCed
    context = MiniRacer::Context.new
    context.eval 'var hello = "world";'

    nil
    GC.start
  end

  def test_it_can_use_snapshots
    snapshot =
      MiniRacer::Snapshot.new(
        'function hello() { return "world"; }; var foo = "bar";'
      )

    context = MiniRacer::Context.new(snapshot: snapshot)

    assert_equal "world", context.eval("hello()")
    assert_equal "bar", context.eval("foo")
  end

  def test_it_can_call_snapshot_function_as_first_use
    snapshot = MiniRacer::Snapshot.new("function add(a, b) { return a + b; }")
    context = MiniRacer::Context.new(snapshot: snapshot)

    assert_equal 5, context.call("add", 2, 3)
  end

  def test_snapshot_size
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not yet implement snapshots"
    end
    snapshot = MiniRacer::Snapshot.new('var foo = "bar";')

    # for some reason sizes seem to change across runs, so we just
    # check it's a positive integer
    assert(snapshot.size > 0)
  end

  def test_snapshot_dump
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not yet implement snapshots"
    end
    snapshot = MiniRacer::Snapshot.new('var foo = "bar";')
    dump = snapshot.dump

    assert_equal(String, dump.class)
    assert_equal(Encoding::ASCII_8BIT, dump.encoding)
    assert_equal(snapshot.size, dump.length)
  end

  def test_snapshot_load
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not yet implement snapshots"
    end
    snapshot =
      MiniRacer::Snapshot.new(
        'var foo = "bar"; function hello() { return "world"; }'
      )
    blob = snapshot.dump

    restored = MiniRacer::Snapshot.load(blob)

    assert_equal(snapshot.size, restored.size)
    assert_equal(Encoding::ASCII_8BIT, restored.dump.encoding)
    assert(
      restored.dump.valid_encoding?,
      "restored snapshot dump should have valid encoding"
    )
    ctx = MiniRacer::Context.new(snapshot: restored)
    assert_equal("bar", ctx.eval("foo"))
    assert_equal("world", ctx.eval("hello()"))
  end

  def test_snapshot_load_with_non_binary_encoding
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not yet implement snapshots"
    end
    snapshot = MiniRacer::Snapshot.new('var foo = "bar";')
    # Force non-binary encoding to exercise the coderange fix.
    # Binary data interpreted as UTF-8 will have broken encoding.
    blob = snapshot.dump.dup.force_encoding("UTF-8")
    assert_equal(Encoding::UTF_8, blob.encoding)
    assert(
      !blob.valid_encoding?,
      "test precondition: blob should have broken UTF-8 encoding"
    )

    restored = MiniRacer::Snapshot.load(blob)

    assert_equal(Encoding::ASCII_8BIT, restored.dump.encoding)
    assert(
      restored.dump.valid_encoding?,
      "restored snapshot should have valid binary encoding"
    )
    ctx = MiniRacer::Context.new(snapshot: restored)
    assert_equal("bar", ctx.eval("foo"))
  end

  def test_invalid_snapshots_throw_an_exception
    begin
      MiniRacer::Snapshot.new("var foo = bar;")
    rescue MiniRacer::SnapshotError => e
      assert(e.backtrace[0].include? "JavaScript")
      got_error = true
    end

    assert(got_error, "should raise")
  end

  def test_an_empty_snapshot_is_valid
    MiniRacer::Snapshot.new("")
    MiniRacer::Snapshot.new
    GC.start
  end

  def test_gc_while_allocating_contexts_and_snapshots
    skip "C extension is only used on CRuby" unless RUBY_ENGINE == "ruby"

    assert_ruby_script(<<~'RUBY')
      GC.stress = true
      context = MiniRacer::Context.new
      snapshot = MiniRacer::Snapshot.allocate
      GC.stress = false

      context.attach("answer", proc { 42 })
      raise "bad callback" unless context.eval("answer()") == 42
      raise "bad snapshot" unless snapshot.dump == ""
    RUBY
  end

  def test_gc_while_decoding_strings
    skip "C extension is only used on CRuby" unless RUBY_ENGINE == "ruby"

    assert_ruby_script(<<~'RUBY')
      context = MiniRacer::Context.new
      context.eval(<<~JS)
        var rows = Array.from({length: 5}, (_, i) =>
          ({["key " + i]: "value " + i, ["\u00E9 " + i]: "\u00E8 " + i}))
      JS
      GC.stress = true
      rows = context.eval("rows")
      GC.stress = false

      expected = Array.new(5) { |i| {"key #{i}" => "value #{i}", "\u00E9 #{i}" => "\u00E8 #{i}"} }
      raise "bad strings: #{rows}" unless rows == expected
    RUBY
  end

  def test_contexts_do_not_use_the_ruby_allocator
    skip "C extension is only used on CRuby" unless RUBY_ENGINE == "ruby"

    # A context is freed by its V8 thread. At process exit, that can happen after
    # Ruby's allocator is gone, which used to crash the process. The timing is too
    # rare to test for, so check that Ruby doesn't count the memory as its own.
    assert_ruby_script(<<~'RUBY')
      GC.disable
      before = GC.stat(:malloc_increase_bytes)
      contexts = Array.new(1_000) { MiniRacer::Context.allocate }
      bytes = GC.stat(:malloc_increase_bytes) - before
      raise "#{bytes} bytes for #{contexts.size} contexts" if bytes > 100_000
    RUBY
  end

  def test_snapshots_can_be_warmed_up_with_no_side_effects
    # shamelessly inspired by https://github.com/v8/v8/blob/5.3.254/test/cctest/test-serialize.cc#L792-L854
    snapshot_source = <<-JS
      function f() { return Math.sin(1); }
      var a = 5;
    JS

    snapshot = MiniRacer::Snapshot.new(snapshot_source)

    warmup_source = <<-JS
      Math.tan(1);
      var a = f();
      Math.sin = 1;
    JS

    warmed_up_snapshot = snapshot.warmup!(warmup_source)

    context = MiniRacer::Context.new(snapshot: snapshot)

    assert_equal 5, context.eval("a")
    assert_equal "function", context.eval("typeof(Math.sin)")
    assert_same snapshot, warmed_up_snapshot
  end

  def test_invalid_warmup_sources_throw_an_exception
    assert_raises(MiniRacer::SnapshotError) do
      MiniRacer::Snapshot.new("Math.sin = 1;").warmup!("var a = Math.sin(1);")
    end
  end

  def test_invalid_warmup_sources_throw_an_exception_2
    assert_raises(TypeError) do
      MiniRacer::Snapshot.new("function f() { return 1 }").warmup!([])
    end
  end

  def test_warming_up_with_invalid_source_does_not_affect_the_snapshot_internal_state
    snapshot = MiniRacer::Snapshot.new("Math.sin = 1;")

    begin
      snapshot.warmup!("var a = Math.sin(1);")
    rescue StandardError
      # do nothing
    end

    context = MiniRacer::Context.new(snapshot: snapshot)

    assert_equal 1, context.eval("Math.sin")
  end

  def test_snapshots_can_be_GCed_without_affecting_contexts_created_from_them
    snapshot = MiniRacer::Snapshot.new("Math.sin = 1;")
    context = MiniRacer::Context.new(snapshot: snapshot)

    # force the snapshot to be GC'ed
    nil
    GC.start

    # the context should still work fine
    assert_equal 1, context.eval("Math.sin")
  end

  def test_isolates_from_snapshot_dont_get_corrupted_if_the_snapshot_gets_warmed_up_or_GCed
    # basically tests that isolates get their own copy of the snapshot and don't
    # get corrupted if the snapshot is subsequently warmed up
    snapshot_source = <<-JS
      function f() { return Math.sin(1); }
      var a = 5;
    JS

    snapshot = MiniRacer::Snapshot.new(snapshot_source)

    warmump_source = <<-JS
      Math.tan(1);
      var a = f();
      Math.sin = 1;
    JS

    snapshot.warmup!(warmump_source)

    context1 = MiniRacer::Context.new(snapshot: snapshot)

    assert_equal 5, context1.eval("a")
    assert_equal "function", context1.eval("typeof(Math.sin)")

    GC.start

    context2 = MiniRacer::Context.new(snapshot: snapshot)

    assert_equal 5, context2.eval("a")
    assert_equal "function", context2.eval("typeof(Math.sin)")
  end

  def test_platform_set_flags_raises_an_exception_if_already_initialized
    # makes sure it's initialized
    MiniRacer::Snapshot.new

    assert_raises(MiniRacer::PlatformAlreadyInitialized) do
      MiniRacer::Platform.set_flags! :noconcurrent_recompilation
    end
  end

  def test_platform_set_flags_rejects_nul_bytes
    require "open3"
    require "rbconfig"

    script = <<~'RUBY'
      require "mini_racer"
      begin
        MiniRacer::Platform.set_flags!("--use-strict\0--single-threaded")
      rescue ArgumentError => e
        exit!(e.message.include?("NUL") ? 0 : 2)
      end
      exit!(1)
    RUBY

    _stdout, stderr, status =
      Open3.capture3(
        RbConfig.ruby,
        "-I#{File.expand_path("../lib", __dir__)}",
        "-e",
        script
      )

    assert status.success?,
           "expected NUL flag rejection, got status #{status.exitstatus}: #{stderr}"
  end

  def test_platform_set_flags_rejects_overly_long_flags
    require "open3"
    require "rbconfig"

    script = <<~'RUBY'
      require "mini_racer"
      begin
        MiniRacer::Platform.set_flags!("--" + "x" * 300)
      rescue ArgumentError => e
        exit!(e.message.include?("too long") ? 0 : 2)
      end
      exit!(1)
    RUBY

    _stdout, stderr, status =
      Open3.capture3(
        RbConfig.ruby,
        "-I#{File.expand_path("../lib", __dir__)}",
        "-e",
        script
      )

    assert status.success?,
           "expected long flag rejection, got status #{status.exitstatus}: #{stderr}"
  end

  def test_platform_set_flags_works
    context = MiniRacer::Context.new

    assert_raises(MiniRacer::RuntimeError) do
      # should fail because of strict mode set for all these tests
      context.eval "x = 28"
    end
  end

  def test_error_on_return_val
    v8 = MiniRacer::Context.new
    assert_raises(MiniRacer::RuntimeError) do
      v8.eval(
        'var o = {}; o.__defineGetter__("bar", function() { return null(); }); o'
      )
    end
  end

  def test_ruby_based_property_in_rval
    v8 = MiniRacer::Context.new
    v8.attach "echo", proc { |x| x }
    assert_equal(
      { "bar" => 42 },
      v8.eval("var o = {get bar() { return echo(42); }}; o")
    )
  end

  def test_function_rval
    context = MiniRacer::Context.new
    context.attach("echo", proc { |msg| msg })
    assert_equal("foo", context.eval("echo('foo')"))
  end

  def test_timeout_thread_reports_failures_without_masking_the_original_error
    # Load TruffleRuby's timeout implementation in isolation: it reopens Context.
    stdout, stderr, status = run_ruby_script <<~'RUBY'
      require "mini_racer/shared"
      context = MiniRacer::Context.allocate
      context.instance_variable_set(:@timeout, 1)
      stopped = Queue.new
      context.define_singleton_method(:stop) { stopped << true; raise "stop failed" }
      MiniRacer.logger = Object.new
      MiniRacer.logger.define_singleton_method(:warn) do |message|
        puts message
        raise "logger failed"
      end

      begin
        context.__send__(:timeout) do
          abort "no timeout" unless stopped.pop(timeout: 10)
          raise ArgumentError, "original"
        end
        abort "missing original error"
      rescue ArgumentError => error
        raise unless error.message == "original"
      end
    RUBY
    assert status.is_a?(Process::Status) && status.success?,
           "#{status}: #{stderr}"
    assert_equal 1, stdout.lines.size
    assert_includes stdout, "stop failed"
    assert_equal stdout, stderr # Kernel.warn fallback
  end

  def test_timeout_in_ruby_land
    skip "TODO(bnoordhuis) need to think on how to interrupt ruby code"
    context = MiniRacer::Context.new(timeout: 50)
    context.attach("sleep", proc { sleep 10 })
    assert_raises(MiniRacer::ScriptTerminatedError) do
      context.eval('sleep(); "hi";')
    end
  end

  def test_undef_mem
    assert_ruby_script <<~'RUBY'
      context = MiniRacer::Context.new(timeout: 100)
      context.attach("marsh", proc do |a, b, c|
        if a.is_a?(MiniRacer::FailedV8Conversion) || b.is_a?(MiniRacer::FailedV8Conversion) || c.is_a?(MiniRacer::FailedV8Conversion)
          next a, b, c
        end
        a[rand(10_000).to_s] = "a"
        b[rand(10_000).to_s] = "b"
        c[rand(10_000).to_s] = "c"
        [a, b, c]
      end)

      begin
        context.eval("var a = [{},{},{}]; while (true) { a = marsh(a[0],a[1],a[2]); }")
        abort "expected an exception"
      rescue StandardError
        # TODO make it raise the correct exception!
      end
    RUBY
  end

  def test_can_dispose_context
    context = MiniRacer::Context.new
    context.dispose
    assert_raises(MiniRacer::ContextDisposedError) { context.eval("a") }
  end

  def test_estimated_size
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not yet implement heap_stats"
    end
    context = MiniRacer::Context.new
    context.eval(<<~JS)
      let a='testing';
      let f=function(foo) { foo + 42 };
    JS

    # whether JIT'd code is on the heap when we measure depends on V8 tiering
    # and GC timing, so warm up until total_heap_size_executable becomes > 0
    stats = nil
    5.times do
      context.eval("for (let i = 0; i < 1000000; i++) { f(10); }")
      stats = context.heap_stats
      break if stats[:total_heap_size_executable] > 0
    end
    # eg: {:total_physical_size=>1280640, :total_heap_size_executable=>4194304, :total_heap_size=>3100672, :used_heap_size=>1205376, :heap_size_limit=>1501560832}
    assert_equal(
      %i[
        external_memory
        heap_size_limit
        malloced_memory
        number_of_detached_contexts
        number_of_native_contexts
        peak_malloced_memory
        total_available_size
        total_global_handles_size
        total_heap_size
        total_heap_size_executable
        total_physical_size
        used_global_handles_size
        used_heap_size
      ].sort,
      stats.keys.sort
    )

    assert_equal 0, stats[:external_memory]
    assert_equal 0, stats[:number_of_detached_contexts]
    stats.delete :external_memory
    stats.delete :number_of_detached_contexts

    assert(
      stats.values.all? { |v| v > 0 },
      "expecting the isolate to have values for all the vals: actual stats #{stats}"
    )
  end

  def test_releasing_memory
    context = MiniRacer::Context.new

    context.low_memory_notification

    start_heap = context.heap_stats[:used_heap_size]

    context.eval("'#{"x" * 1_000_000}'")

    context.low_memory_notification

    end_heap = context.heap_stats[:used_heap_size]

    assert(
      (end_heap - start_heap).abs < 1000,
      "expecting most of the 1_000_000 long string to be freed"
    )
  end

  def test_bad_params
    error =
      assert_raises(ArgumentError) { MiniRacer::Context.new(random: :thing) }
    assert_equal "unknown keyword: :random", error.message
  end

  def test_non_symbol_keywords_raise
    assert_ruby_script <<~'RUBY'
      [
        -> { MiniRacer::Context.new(**{ "timeout" => 100 }) },
        -> { MiniRacer::Context.new(**{ 1 => 2 }) },
        -> { MiniRacer::Context.new(**{ Object.new => 1 }) }
      ].each do |call|
        begin
          call.call
          abort "expected ArgumentError"
        rescue ArgumentError => e
          abort "unexpected message: #{e.message.inspect}" unless e.message.start_with?("unknown keyword:")
        end
      end
    RUBY
  end

  def test_heap_stats_ignores_setters_on_object_prototype
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    assert_ruby_script <<~'RUBY'
      ['throw new Error("boom")', 'this.boom = Symbol("unserializable")'].each do |body|
        context = MiniRacer::Context.new
        context.eval(<<~JS)
          Object.defineProperty(Object.prototype, "total_heap_size", {
            configurable: true,
            set(_value) { #{body} }
          })
          null
        JS
        abort "bad heap_stats" unless context.heap_stats[:total_heap_size] > 0
      end
    RUBY
  end

  def test_ensure_gc
    context = MiniRacer::Context.new(ensure_gc_after_idle: 1)
    context.low_memory_notification

    start_heap = context.heap_stats[:used_heap_size]

    context.eval("'#{"x" * 10_000_000}'")

    # Give the context idle time between measurements; each heap_stats call
    # itself wakes V8. Wait for the heap to shrink rather than assuming when it will.
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
    end_heap = nil
    loop do
      sleep 0.01
      end_heap = context.heap_stats[:used_heap_size]
      if (end_heap - start_heap).abs < 1000 ||
           Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        break
      end
    end

    assert(
      (end_heap - start_heap).abs < 1000,
      "expecting most of the 1_000_000 long string to be freed"
    )
  end

  def test_eval_with_filename
    context = MiniRacer::Context.new()
    context.eval("var foo = function(){baz();}", filename: "b/c/foo1.js")

    got_error = false
    begin
      context.eval("foo()", filename: "baz1.js")
    rescue MiniRacer::RuntimeError => e
      assert_match(/foo1.js/, e.backtrace[0])
      assert_match(/baz1.js/, e.backtrace[1])
      got_error = true
    end

    assert(got_error, "should raise")
  end

  def test_eval_module_requires_eval_await
    context = MiniRacer::Context.new
    err =
      assert_raises(ArgumentError) do
        context.eval("export const a = 1", module: true)
      end
    assert_includes err.message, "eval_await"
    assert_equal 2, context.eval("1 + 1", module: false)
  end

  def test_estimated_size_when_disposed
    context = MiniRacer::Context.new
    context.eval("let a='testing';")
    context.dispose

    assert_raises(MiniRacer::ContextDisposedError) { context.heap_stats }
  end

  def test_can_dispose
    skip "takes too long"
    #
    # junk_it_up
    # 3.times do
    #   GC.start(full_mark: true, immediate_sweep: true)
    # end
  end

  def junk_it_up
    1000.times do
      context = MiniRacer::Context.new
      context.dispose
    end
  end

  def test_attached_recursion
    context = MiniRacer::Context.new
    context.attach("a", proc { |a| a })
    context.attach("b", proc { |a| a })

    context.eval("const obj = {get r(){ b() }}; a(obj);")
  end

  def test_native_warnings_use_the_calling_ruby_thread
    skip "CRuby native diagnostics" unless RUBY_ENGINE == "ruby"

    [false, true].each do |single_threaded|
      _, stderr, status = run_ruby_script <<~RUBY
        MiniRacer::Platform.set_flags!(:single_threaded) if #{single_threaded}
        context = MiniRacer::Context.new
        context.attach("recurse", ->(n) { n.zero? ? 42 : context.call("recurse", n - 1) })

        warnings = []
        MiniRacer.logger = Object.new
        MiniRacer.logger.define_singleton_method(:warn) do |message|
          warnings << [message, Thread.current, context.eval("6 * 7")]
        end
        raise unless context.call("recurse", 50) == 42
        expected = "mini_racer: deep js->ruby->js recursion, depth=50"
        raise warnings.inspect unless warnings == [[expected, Thread.current, 42]]

        MiniRacer.logger.define_singleton_method(:warn) { |_| throw :done, :caught }
        raise unless catch(:done) { context.call("recurse", 50) } == :caught
        MiniRacer.logger = nil
        raise unless context.call("recurse", 50) == 42
      RUBY
      assert status.is_a?(Process::Status) && status.success?,
             "#{status}: #{stderr}"
      assert_empty stderr
    end
  end

  def test_heap_dump
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not yet implement heap_dump"
    end
    f = Tempfile.new("heap")
    path = f.path
    f.unlink

    context = MiniRacer::Context.new
    context.eval("let x = 1000;")
    context.write_heap_snapshot(path)

    dump = File.read(path)

    assert dump.length > 0

    FileUtils.rm(path)
  end

  def test_pipe_leak
    # in Ruby 2.7 pipes will stay open for longer
    # make sure that we clean up early so pipe file
    # descriptors are not kept around
    context = MiniRacer::Context.new(timeout: 1000)
    10_000.times { |_i| context.eval("'hello'") }
  end

  def test_symbol_support
    context = MiniRacer::Context.new()
    if RUBY_ENGINE == "truffleruby"
      # This seems the correct behavior, but it was changed in https://github.com/rubyjs/mini_racer/pull/325#discussion_r1907113432
      assert_equal :foo, context.eval("Symbol('foo')")
      assert_equal :undefined, context.eval("Symbol()") # should not crash
    else
      assert_equal "foo", context.eval("Symbol('foo')")
      assert_nil context.eval("Symbol()") # should not crash
    end
  end

  # Issue #447: isolate these regressions because serialization can abort Ruby.
  def test_eval_nested_symbol_returns_serialization_error
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    assert_ruby_script <<~'RUBY'
      context = MiniRacer::Context.new
      [
        '({a: Symbol("s")})',
        '[Symbol("s")]',
        'new Map([[Symbol("s"), 1]])',
        'new Map([["a", Symbol("s")]])',
        'new Map([[function key() {}, 1]])'
      ].each do |expression|
        result = context.eval(expression)
        unless result.is_a?(Hash) && result["error"].is_a?(String) &&
            result["error"].include?("could not be cloned")
          abort "#{expression}: expected a serialization error object, got #{result.inspect}"
        end
        abort "Context is unusable after #{expression}" unless context.eval("1 + 1") == 2
      end
    RUBY
  end

  def test_call_nested_symbol_returns_serialization_error
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    assert_ruby_script <<~'RUBY'
      context = MiniRacer::Context.new
      [
        '({a: Symbol("s")})',
        '[Symbol("s")]',
        'new Map([[Symbol("s"), 1]])',
        'new Map([["a", Symbol("s")]])',
        'new Map([[function key() {}, 1]])'
      ].each do |expression|
        context.eval("function nestedSymbol() { return #{expression}; }")
        result = context.call("nestedSymbol")
        unless result.is_a?(Hash) && result["error"].is_a?(String) &&
            result["error"].include?("could not be cloned")
          abort "#{expression}: expected a serialization error object, got #{result.inspect}"
        end
        abort "Context is unusable after #{expression}" unless context.eval("1 + 1") == 2
      end
    RUBY
  end

  def test_call_with_deep_ruby_graph_raises_depth_error
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    ctx = MiniRacer::Context.new
    ctx.eval("function f(x) { return 1 }")
    deep = []
    20_000.times { deep = [deep] }

    error = assert_raises(MiniRacer::RuntimeError) { ctx.call("f", deep) }
    assert_match(/max depth exceeded/, error.message)
    assert_equal 2, ctx.eval("1 + 1")
  end

  # Each level used to run its getter twice, so this took 2**depth steps.
  def test_getter_recursing_through_callback_does_not_hang
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    assert_ruby_script <<~'RUBY'
      context = MiniRacer::Context.new
      context.attach("f", proc { context.eval("({ get x() { return f() }, a: 1 })") })
      begin
        context.eval("f()")
        abort "expected an error"
      rescue SystemStackError, MiniRacer::RuntimeError
      end
      abort "context unusable" unless context.eval("1 + 1") == 2
    RUBY
  end

  # V8 can't serialize a response, not even an error, when the stack is used up.
  # That made nested calls hang, ignoring any timeout, and heap_stats abort.
  def test_callback_using_context_near_the_stack_limit
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    assert_ruby_script <<~'RUBY'
      context = MiniRacer::Context.new
      operation = nil
      context.attach("callback", proc { operation.call; 1 })
      context.eval("function identity(x) { return x }")
      [
        -> { context.eval("({ a: 1 })") },
        -> { context.call("identity", [1]) },
        -> { context.heap_stats }
      ].each do |op|
        operation = op
        # the padding changes how much of the stack is left for the callback
        8.times do |i|
          padding = (["n"] * i).join(",")
          context.eval(<<~JS)
            function recurse(n) {
              const padding = [#{padding}]
              try { return recurse(n + 1) } catch (e) { return callback() }
            }
          JS
          result = context.eval("recurse(0)")
          abort "expected 1, got #{result.inspect}" unless result == 1
        end
      end
    RUBY
  end

  def test_values_that_v8_cannot_clone
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    context = MiniRacer::Context.new
    wasm =
      "new WebAssembly.Module(new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0]))"
    assert_equal [{}, 1], context.eval("[#{wasm}, 1]")
    assert_equal [{}, 1], context.eval("[new SharedArrayBuffer(8), 1]")
    assert_equal({ "a" => 1 }, context.eval("({ a: 1, f() { return '\0' } })"))
    expected = { "error" => "Error: Symbol(x) could not be cloned." }
    assert_equal expected, context.eval("[Symbol('x')]")

    # Errors from JavaScript are not mistaken for V8's, whatever they say.
    [
      "new Error('could not be cloned')",
      "{ toString() { return 'could not be cloned' } }"
    ].each do |error|
      context.eval("var calls = 0")
      e =
        assert_raises(MiniRacer::RuntimeError) do
          context.eval("({ get x() { calls++; throw #{error} } })")
        end
      assert_includes e.message, "could not be cloned"
      assert_equal 1, context.eval("calls")
    end
  end

  def test_attached_callback_result_serialization_failure_does_not_hang
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    stdout, stderr, status = run_ruby_script(<<~'RUBY', timeout: 20)
      ctx = MiniRacer::Context.new
      bad_time = Object.new
      def bad_time.to_time; raise "to_time boom"; end
      bad_binary = MiniRacer::Binary.allocate
      bad_binary.instance_variable_set(:@data, nil)
      bad_respond = Object.new
      def bad_respond.respond_to?(*); raise "respond boom"; end
      deep = []
      20_000.times { deep = [deep] }

      [
        ["to_time", -> { bad_time }, RuntimeError, "to_time boom"],
        ["binary", -> { bad_binary }, TypeError, "expected String"],
        ["respond_to", -> { bad_respond }, RuntimeError, "respond boom"],
        ["deep", -> { deep }, MiniRacer::InternalError, "max depth exceeded"]
      ].each do |label, callback, expected_class, expected_message|
        ctx.attach("callback_under_test", callback)
        begin
          ctx.eval("callback_under_test()")
          abort "#{label}: expected an exception"
        rescue Exception => e
          unless e.is_a?(expected_class) && e.message.include?(expected_message)
            abort "#{label}: unexpected #{e.class}: #{e.message}"
          end
        end
        abort "#{label}: context unusable" unless ctx.eval("1 + 1") == 2
        puts "#{label}: ok"
      end
    RUBY

    assert status.is_a?(Process::Status) && status.success?, <<~MSG
      callback-result serialization hung or crashed
      stdout:
      #{stdout}
      stderr:
      #{stderr}
    MSG
    assert_equal 4, stdout.lines.grep(/: ok\n\z/).length
  end

  def test_callback_internal_error_construction_failure_does_not_hang
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    stdout, stderr, status = run_ruby_script(<<~'RUBY', timeout: 20)
      ctx = MiniRacer::Context.new
      deep = []
      20_000.times { deep = [deep] }
      class MiniRacer::InternalError
        def initialize(*)
          raise "init boom"
        end
      end
      ctx.attach("callback_under_test", proc { deep })
      begin
        ctx.eval("callback_under_test()")
        abort "expected an exception"
      rescue Exception => e
        abort "unexpected exception: #{e.class}: #{e.message}" unless e.message.include?("init boom")
      end
      abort "context unusable" unless ctx.eval("1 + 1") == 2
      puts "ok"
    RUBY

    assert status.is_a?(Process::Status) && status.success?, <<~MSG
      callback internal-error construction hung or crashed
      stdout:
      #{stdout}
      stderr:
      #{stderr}
    MSG
    assert_equal "ok\n", stdout
  end

  def test_attached_callback_exception_formatting_failure_does_not_hang
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    stdout, stderr, status = run_ruby_script(<<~'RUBY', timeout: 20)
      ctx = MiniRacer::Context.new
      [
        Class.new(StandardError) { def to_s; raise "format boom"; end },
        Class.new(StandardError) { def to_s; :symbol; end },
        Class.new(StandardError) { def to_s; Object.new; end }
      ].each_with_index do |klass, index|
        ctx.attach("callback_under_test", proc { raise klass, "ignored" })
        begin
          ctx.eval("callback_under_test()")
          abort "#{index}: expected an exception"
        rescue Exception => e
          abort "#{index}: unexpected #{e.class}" unless e.is_a?(klass)
        end
        abort "#{index}: context unusable" unless ctx.eval("1 + 1") == 2
        puts "#{index}: ok"
      end
    RUBY

    assert status.is_a?(Process::Status) && status.success?, <<~MSG
      callback-exception formatting hung or crashed
      stdout:
      #{stdout}
      stderr:
      #{stderr}
    MSG
    assert_equal 3, stdout.lines.grep(/: ok\n\z/).length
  end

  def test_callback_exception_formatting_reentry_preserves_exception
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    stdout, stderr, status = run_ruby_script(<<~'RUBY', timeout: 20)
      ctx = MiniRacer::Context.new
      klass = Class.new(StandardError) do
        define_method(:to_s) do
          ctx.eval("1 + 1")
          "formatted"
        end
      end
      ctx.attach("callback_under_test", proc { raise klass, "original" })
      begin
        ctx.eval("callback_under_test()")
        abort "expected an exception"
      rescue Exception => e
        abort "lost original exception: #{e.class}" unless e.is_a?(klass)
      end
      abort "context unusable" unless ctx.eval("1 + 1") == 2
      puts "ok"
    RUBY

    assert status.is_a?(Process::Status) && status.success?, <<~MSG
      callback exception formatting reentry failed
      stdout:
      #{stdout}
      stderr:
      #{stderr}
    MSG
    assert_equal "ok\n", stdout
  end

  def test_stop_during_exception_formatting_does_not_poison_context
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    stdout, stderr, status = run_ruby_script(<<~'RUBY', timeout: 20)
      ctx = MiniRacer::Context.new
      ctx.attach("stop_now", proc { ctx.stop; 1 })
      begin
        ctx.eval("Error.prepareStackTrace = () => { stop_now(); return 'stack' }; throw new Error('boom')")
      rescue Exception
      end
      abort "context poisoned" unless ctx.eval("1+1") == 2

      begin
        ctx.eval("({ get x() { stop_now(); return 1 } })")
      rescue Exception
      end
      puts ctx.eval("1+1")
    RUBY

    assert status.is_a?(Process::Status) && status.success?, <<~MSG
      context poisoned by termination during exception formatting
      stdout:
      #{stdout}
      stderr:
      #{stderr}
    MSG
    assert_equal "2\n", stdout
  end

  def test_snapshot_new_with_intl_does_not_abort
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    stdout, stderr, status = run_ruby_script(<<~'RUBY', timeout: 20)
      [
        "new Intl.DateTimeFormat('en')",
        "var x = new Intl.DateTimeFormat('en')",
        "globalThis.x = new Intl.DateTimeFormat('en')",
        "let x = new Intl.Collator('en')",
        "const C = Object.getOwnPropertyDescriptor(Intl, 'DateTimeFormat').value; globalThis.x = new C('en')"
      ].each do |source|
        begin
          snapshot = MiniRacer::Snapshot.new(source)
          MiniRacer::Context.new(snapshot: snapshot)
          abort "#{source}: expected SnapshotError"
        rescue MiniRacer::SnapshotError
          puts "snapshot_error"
        end
      end
    RUBY

    assert status.is_a?(Process::Status) && status.success?, <<~MSG
      Snapshot.new with Intl aborted
      stdout:
      #{stdout}
      stderr:
      #{stderr}
    MSG
    assert_equal 5, stdout.lines.grep(/\Asnapshot_error\n\z/).length
  end

  def test_snapshot_warmup_with_intl_does_not_abort
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    stdout, stderr, status = run_ruby_script(<<~'RUBY', timeout: 20)
      [
        "new Intl.DateTimeFormat('en')",
        "var formatter = new Intl.DateTimeFormat('en'); f()",
        "globalThis.formatter = new Intl.Collator('en'); f()",
        "const C = Object.getOwnPropertyDescriptor(Intl, 'DateTimeFormat').value; var formatter = new C('en'); f()"
      ].each do |source|
        snapshot = MiniRacer::Snapshot.new("function f() { return 1 }")
        snapshot.warmup!(source)
        ctx = MiniRacer::Context.new(snapshot: snapshot)
        abort "#{source}: bad context" unless ctx.eval("f()") == 1
        puts "ok 1"
      end
    RUBY

    assert status.is_a?(Process::Status) && status.success?, <<~MSG
      Snapshot#warmup! with Intl aborted
      stdout:
      #{stdout}
      stderr:
      #{stderr}
    MSG
    assert_equal 4, stdout.lines.grep(/\Aok 1\n\z/).length
  end

  def test_snapshot_with_throwing_intl_getter_can_be_warmed_up
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    snapshot = MiniRacer::Snapshot.new(<<~JS)
      Object.defineProperty(globalThis, "Intl", { get() { throw new Error("boom") } })
    JS
    snapshot.warmup!("1")
    context = MiniRacer::Context.new(snapshot: snapshot)
    assert_equal 2, context.eval("1 + 1")
  end

  def test_snapshot_rejects_freezing_objects_that_v8_adds_to
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    stdout, stderr, status = run_ruby_script(<<~'RUBY', timeout: 20)
      [
        "Object.preventExtensions(globalThis)",
        "Object.freeze(globalThis)",
        "Object.freeze(Error)",
        "Object.freeze(Iterator)",
        "Object.freeze(Iterator.prototype)",
        "Object.defineProperty(Error, 'stackTraceLimit', { value: 50 })",
        "Object.defineProperty(globalThis, 'Intl', { configurable: false })"
      ].each do |source|
        begin
          snapshot = MiniRacer::Snapshot.new(source)
          MiniRacer::Context.new(snapshot: snapshot)
          puts "#{source}: accepted"
        rescue MiniRacer::SnapshotError => e
          puts e.message
        end
      end
    RUBY

    assert status.is_a?(Process::Status) && status.success?, <<~MSG
      creating a context from a snapshot aborted
      stdout:
      #{stdout}
      stderr:
      #{stderr}
    MSG
    assert_equal <<~TEXT, stdout
      Making globalThis non-extensible is not supported in Snapshot.new scripts
      Making globalThis non-extensible is not supported in Snapshot.new scripts
      Making Error non-extensible is not supported in Snapshot.new scripts
      Making Iterator non-extensible is not supported in Snapshot.new scripts
      Making Iterator.prototype non-extensible is not supported in Snapshot.new scripts
      Making Error.stackTraceLimit non-configurable is not supported in Snapshot.new scripts
      Making globalThis.Intl non-configurable is not supported in Snapshot.new scripts
    TEXT
  end

  def test_snapshot_keeps_properties_that_v8_also_adds
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    stdout, stderr, status = run_ruby_script(<<~'RUBY', timeout: 20)
      snapshot = MiniRacer::Snapshot.new(<<~JS)
        Error.stackTraceLimit = 50;
        for (const name of ["concat", "zip", "zipKeyed"]) Iterator[name] = () => name;
        for (const name of ["join", "includes"]) Iterator.prototype[name] = () => name;
        // putting them back must not be affected by this
        Object.defineProperty(Object.prototype, "get", { value: () => 1 });
      JS
      check = "[Error.stackTraceLimit, Iterator.concat(), Iterator.zip(), Iterator.zipKeyed(), " \
        "[].values().join(), [].values().includes()].join()"
      puts MiniRacer::Context.new(snapshot: snapshot).eval(check)
      loaded = MiniRacer::Snapshot.load(snapshot.dump)
      puts MiniRacer::Context.new(snapshot: loaded).eval(check)
      loaded.warmup!("if (#{check} !== '50,concat,zip,zipKeyed,join,includes') throw new Error(#{check})")
      puts MiniRacer::Context.new(snapshot: loaded).eval(check)
    RUBY

    assert status.is_a?(Process::Status) && status.success?, <<~MSG
      creating a context from a snapshot aborted
      stdout:
      #{stdout}
      stderr:
      #{stderr}
    MSG
    assert_equal "50,concat,zip,zipKeyed,join,includes\n" * 3, stdout
  end

  def test_context_can_release_properties_kept_from_snapshot
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    snapshot = MiniRacer::Snapshot.new("Iterator.concat = () => 1")
    context = MiniRacer::Context.new(snapshot: snapshot)
    context.eval(
      "var ref = new WeakRef(Iterator.concat); delete Iterator.concat"
    )
    context.low_memory_notification
    assert context.eval("ref.deref() === undefined")
  end

  # V8 adds some built-ins to each context it creates from a snapshot, and aborts
  # the process if it can't. If this fails after a V8 upgrade, update the list in
  # snapshot_guard_source to match.
  def test_snapshot_guard_covers_what_v8_adds
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    stdout, stderr, status = run_ruby_script(<<~'RUBY', timeout: 20)
      snapshot = MiniRacer::Snapshot.new(<<~JS)
        const guarded = [Error, Iterator, Iterator.prototype];
        const names = () => guarded.map((object) => Reflect.ownKeys(object).map(String));
        const before = names();
        // V8 must not need to add anything to the other built-ins, including the
        // prototypes that can only be reached from these values
        const hidden = [
          [].values(), "".matchAll(/a/g), ""[Symbol.iterator](), new Map().values(), new Set().values(),
          [].values().map(String), Iterator.from({ next() {} }),
          async () => {}, (function* () {})(), (async function* () {})()
        ];
        const seen = new Set([globalThis, ...guarded]);
        const freezeAll = (object) => {
          const found = [Object.getPrototypeOf(object)];
          for (const key of Reflect.ownKeys(object)) {
            const { value, get, set } = Object.getOwnPropertyDescriptor(object, key);
            found.push(value, get, set);
          }
          for (const next of found) {
            if (Object(next) !== next || seen.has(next)) continue;
            seen.add(next);
            freezeAll(next);
            Object.freeze(next);
          }
        };
        [...seen, hidden].forEach(freezeAll);
      JS
      context = MiniRacer::Context.new(snapshot: snapshot)
      added = context.eval("names().map((list, i) => list.filter((name) => !before[i].includes(name)))")
      p added.map(&:sort)
    RUBY

    assert status.is_a?(Process::Status) && status.success?, <<~MSG
      creating a context from a snapshot with frozen built-ins aborted
      stdout:
      #{stdout}
      stderr:
      #{stderr}
    MSG
    expected = [%w[stackTraceLimit], %w[concat zip zipKeyed], %w[includes join]]
    assert_equal "#{expected.inspect}\n", stdout
  end

  def test_snapshot_intl_descriptor_without_getter_is_snapshot_safe
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    stdout, stderr, status = run_ruby_script(<<~'RUBY', timeout: 20)
      snapshot = MiniRacer::Snapshot.new(
        "globalThis.intlDescriptor = Object.getOwnPropertyDescriptor(globalThis, 'Intl')"
      )
      ctx = MiniRacer::Context.new(snapshot: snapshot)
      puts ctx.eval("1 + 1")

      exploit = <<~JS
        const saved = Object.getOwnPropertyDescriptor(globalThis, "Intl");
        Object.defineProperty(globalThis, "Intl", { value: null });
        Object.defineProperty(Object.prototype, "get", {
          get() {
            globalThis.formatter = new (saved.get().DateTimeFormat)("en");
            return undefined;
          },
          configurable: true
        });
      JS
      snapshot = MiniRacer::Snapshot.new(exploit)
      ctx = MiniRacer::Context.new(snapshot: snapshot)
      puts ctx.eval("1 + 1")

      snapshot = MiniRacer::Snapshot.new(
        "Object.defineProperty(globalThis, 'Intl', { configurable: true, get() { return 123 } })"
      )
      ctx = MiniRacer::Context.new(snapshot: snapshot)
      puts ctx.eval("Intl")
    RUBY

    assert status.is_a?(Process::Status) && status.success?, <<~MSG
      Intl descriptor handling aborted snapshot creation
      stdout:
      #{stdout}
      stderr:
      #{stderr}
    MSG
    assert_equal "2\n2\n123\n", stdout
  end

  def test_snapshot_allows_locale_builtins_without_intl_access
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    stdout, stderr, status = run_ruby_script(<<~'RUBY', timeout: 20)
      [
        "(1234.5).toLocaleString('en')",
        "new Date(0).toLocaleDateString('en')",
        "'a'.localeCompare('b', 'en')"
      ].each do |source|
        snapshot = MiniRacer::Snapshot.new(source)
        ctx = MiniRacer::Context.new(snapshot: snapshot)
        abort "#{source}: bad context" unless ctx.eval("1 + 1") == 2
        puts "ok"
      end
    RUBY

    assert status.is_a?(Process::Status) && status.success?, <<~MSG
      locale builtin snapshot failed
      stdout:
      #{stdout}
      stderr:
      #{stderr}
    MSG
    assert_equal 3, stdout.lines.grep(/\Aok\n\z/).length
  end

  def test_snapshot_script_does_not_affect_replies
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    assert_ruby_script <<~'RUBY'
      [
        'Object.defineProperty(globalThis, "Map", { get() { throw new Error("boom") } })',
        'Object.defineProperty(Array.prototype, "0", { set(_value) { throw new Error("boom") } })',
        'Object.defineProperty(Array.prototype, "1", { get() { return undefined } })',
        'Object.defineProperty(Object.prototype, "error", { set(_value) { throw new Error("boom") } })',
        'Array.isArray = () => false; Object.entries = () => []'
      ].each do |source|
        snapshot = MiniRacer::Snapshot.new(<<~JS)
          var collections = [new Map([[1, 2], [3, () => {}]]), new Set([4, () => {}])]
          #{source}
        JS
        warmed_up = MiniRacer::Snapshot.load(snapshot.dump).warmup!("1")
        [snapshot, warmed_up].each do |s|
          context = MiniRacer::Context.new(snapshot: s)
          context.attach("cb", proc { |x| x })
          results = [
            context.eval('["P", 123]'),
            context.eval("cb(42)"),
            context.eval("[1, () => {}, { a: 2, f() {} }]"),
            context.eval("collections"),
            context.eval("[Symbol('x')]")["error"].include?("could not be cloned")
          ]
          expected = [["P", 123], 42, [1, { "a" => 2 }], [{ 1 => 2 }, [4]], true]
          abort "#{source}: #{results}" unless results == expected
        end
      end
    RUBY
  end

  def test_snapshot_runs_pending_finalizers
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    assert_ruby_script <<~'RUBY'
      snapshot = MiniRacer::Snapshot.new(<<~JS)
        globalThis.sum = 0
        globalThis.registry = new FinalizationRegistry((n) => { sum += n })
        registry.register({}, 40)
        registry.register({}, 2)
      JS
      sum = MiniRacer::Context.new(snapshot: snapshot).eval("sum")
      abort "bad sum: #{sum}" unless sum == 42

      # Snapshot.new replaces this accessor after running the callbacks.
      snapshot = MiniRacer::Snapshot.new(<<~JS)
        globalThis.registry = new FinalizationRegistry(() => {})
        const { get, set } = Object.getOwnPropertyDescriptor(globalThis, "Intl")
        registry.register(get, 1)
        registry.register(set, 1)
      JS
      MiniRacer::Context.new(snapshot: snapshot.warmup!("1")).eval("1")

      # But not if the script changed it.
      snapshot = MiniRacer::Snapshot.new(<<~JS)
        globalThis.registry = new FinalizationRegistry(() => {})
        Object.defineProperty(globalThis, "Intl", { set(value) { globalThis.result = value } })
        registry.register(Object.getOwnPropertyDescriptor(globalThis, "Intl").set, 1)
      JS
      result = MiniRacer::Context.new(snapshot: snapshot).eval("Intl = 42; result")
      abort "lost setter: #{result}" unless result == 42

      ["", "for (let i = 0; i < 20; i++) new ArrayBuffer(60_000_000)"].each do |allocate|
        MiniRacer::Snapshot.new(<<~JS)
          globalThis.registry = new FinalizationRegistry(() => {
            registry.register({}, 1)
            #{allocate}
          })
          registry.register({}, 1)
        JS
        abort "expected SnapshotError"
      rescue MiniRacer::SnapshotError => e
        abort e.message unless e.message.include?("FinalizationRegistry")
      end
    RUBY
  end

  def test_snapshot_rejects_buffers_that_v8_cannot_serialize
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    assert_ruby_script <<~'RUBY'
      [
        "new ArrayBuffer(2 ** 32)",
        "new ArrayBuffer(0, { maxByteLength: 2 ** 32 })",
        "new Uint8Array(new ArrayBuffer(0, { maxByteLength: 2 ** 32 }))"
      ].each do |expression|
        begin
          MiniRacer::Snapshot.new("globalThis.x = #{expression}")
          abort "#{expression}: expected SnapshotError"
        rescue MiniRacer::SnapshotError => e
          abort e.message unless e.message.include?("RangeError")
        end
      end
    RUBY
  end

  def test_empty_loaded_snapshot_can_be_warmed_up
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    stdout, stderr, status = run_ruby_script(<<~'RUBY', timeout: 20)
      ctx = MiniRacer::Context.new(snapshot: MiniRacer::Snapshot.load(""))
      abort "empty snapshot context failed" unless ctx.eval("1 + 1") == 2

      snapshot = MiniRacer::Snapshot.load("")
      snapshot.warmup!("1")
      ctx = MiniRacer::Context.new(snapshot: snapshot)
      puts ctx.eval("1 + 1")
    RUBY

    assert status.is_a?(Process::Status) && status.success?, <<~MSG
      empty loaded snapshot warmup aborted
      stdout:
      #{stdout}
      stderr:
      #{stderr}
    MSG
    assert_equal "2\n", stdout
  end

  def test_snapshot_dump_does_not_expose_internal_blob
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    stdout, stderr, status = run_ruby_script(<<~'RUBY', timeout: 20)
      snapshot = MiniRacer::Snapshot.new("var a = 1")
      dump = snapshot.dump
      dump.setbyte(dump.bytesize - 1, dump.getbyte(dump.bytesize - 1) ^ 1)
      ctx = MiniRacer::Context.new(snapshot: snapshot)
      puts ctx.eval("1 + 1")
    RUBY

    assert status.is_a?(Process::Status) && status.success?, <<~MSG
      mutating Snapshot#dump corrupted the snapshot
      stdout:
      #{stdout}
      stderr:
      #{stderr}
    MSG
    assert_equal "2\n", stdout
  end

  def test_malformed_snapshot_blobs_raise_snapshot_error
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    stdout, stderr, status = run_ruby_script(<<~'RUBY', timeout: 20)
      require "zlib"

      valid = MiniRacer::Snapshot.new("var a = 1").dump.dup
      version = valid.dup
      version.setbyte(16, version.getbyte(16) ^ 1)
      checksum = valid.dup
      checksum.setbyte(checksum.bytesize - 1, checksum.getbyte(checksum.bytesize - 1) ^ 1)
      zero_section = valid.dup
      context_count = zero_section.byteslice(0, 4).unpack1("V")
      startup_offset = (88 + context_count * 4 + 7) & ~7
      zero_section[80, 4] = [startup_offset].pack("V")
      zero_section[8, 4] = [Zlib.adler32(zero_section.byteslice(12..), 0)].pack("V")

      blobs = [
        ["version", version],
        ["tail", valid.byteslice(0, valid.bytesize - 16)],
        ["half", valid.byteslice(0, valid.bytesize / 2)],
        ["random", "\xFF".b * 1000],
        ["checksum", checksum],
        ["zero_section", zero_section]
      ]
      blobs.each do |label, blob|
        begin
          snapshot = MiniRacer::Snapshot.load(blob)
          MiniRacer::Context.new(snapshot: snapshot)
          puts "#{label}: accepted"
        rescue MiniRacer::SnapshotError
          puts "#{label}: rejected"
        end
      end
    RUBY

    assert status.is_a?(Process::Status) && status.success?, <<~MSG
      malformed snapshot aborted
      stdout:
      #{stdout}
      stderr:
      #{stderr}
    MSG
    assert_equal 6, stdout.lines.grep(/rejected/).length, stdout
  end

  def test_single_threaded_callback_and_snapshot_faults_do_not_abort
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    stdout, stderr, status = run_ruby_script(<<~'RUBY', timeout: 20)
      MiniRacer::Platform.set_flags! :single_threaded

      ctx = MiniRacer::Context.new
      bad = Object.new
      def bad.to_time; raise "boom"; end
      ctx.attach("callback_under_test", proc { bad })
      begin
        ctx.eval("callback_under_test()")
      rescue Exception
      end
      abort "callback context unusable" unless ctx.eval("1 + 1") == 2

      begin
        snapshot = MiniRacer::Snapshot.new("new Intl.DateTimeFormat('en')")
        ctx = MiniRacer::Context.new(snapshot: snapshot)
        abort "intl snapshot context failed" unless ctx.eval("1 + 1") == 2
      rescue MiniRacer::SnapshotError
      end

      snapshot = MiniRacer::Snapshot.load("")
      snapshot.warmup!("1")
      ctx = MiniRacer::Context.new(snapshot: snapshot)
      puts ctx.eval("1 + 1")
    RUBY

    assert status.is_a?(Process::Status) && status.success?, <<~MSG
      single-threaded callback/snapshot fault
      stdout:
      #{stdout}
      stderr:
      #{stderr}
    MSG
    assert_equal "2\n", stdout
  end

  def test_infinite_object_js
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not yet implement marshal_stack_depth"
    end
    context = MiniRacer::Context.new
    context.attach("a", proc { |a| a })

    js = <<~JS
      var d=0;
      function get(z) {
        z.depth=d++; // this isn't necessary to make it infinite, just to make it more obvious that it is
        Object.defineProperty(z,'foo',{get(){var r={};return get(r);},enumerable:true})
        return z;
      }
      a(get({}));
    JS

    assert_raises(MiniRacer::RuntimeError) { context.eval(js) }
  end

  def test_deep_object_js
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not yet implement marshal_stack_depth"
    end
    context = MiniRacer::Context.new
    context.attach("a", proc { |a| a })

    # stack depth should be enough to marshal the object
    assert_equal [[[]]], context.eval("let arr = [[[]]]; a(arr)")

    # too deep
    assert_raises(MiniRacer::RuntimeError) do
      context.eval("let arr = [[[[[[[[]]]]]]]]; a(arr)")
    end
  end

  def test_wasm_ref
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not support WebAssembly"
    end
    context = MiniRacer::Context.new
    expected = {}
    actual =
      context.eval(
        "
      var b = [0,97,115,109,1,0,0,0,1,26,5,80,0,95,0,80,0,95,1,127,0,96,0,1,110,96,1,100,2,1,111,96,0,1,100,3,3,4,3,3,2,4,7,26,2,12,99,114,101,97,116,101,83,116,114,117,99,116,0,1,7,114,101,102,70,117,110,99,0,2,9,5,1,3,0,1,0,10,23,3,8,0,32,0,20,2,251,27,11,7,0,65,12,251,0,1,11,4,0,210,0,11,0,44,4,110,97,109,101,1,37,3,0,11,101,120,112,111,114,116,101,100,65,110,121,1,12,99,114,101,97,116,101,83,116,114,117,99,116,2,7,114,101,102,70,117,110,99]
      var o = new WebAssembly.Instance(new WebAssembly.Module(new Uint8Array(b))).exports
      o.refFunc()(o.createStruct) // exotic object
    "
      )
    assert_equal expected, actual
  end

  def test_proxy_support
    js = <<~JS
      function MyProxy(reference) {
        return new Proxy(function() {}, {
          get: function(obj, prop) {
            if (prop === Symbol.toPrimitive) return reference[prop];
            return new MyProxy(reference.concat(prop));
          },
          apply: function(target, thisArg, argumentsList) {
            myFunctionLogger(reference);
          }
        });
      };
      (new MyProxy([])).function_call(new MyProxy([])-1)
    JS
    context = MiniRacer::Context.new()
    context.attach("myFunctionLogger", ->(property) {})
    context.eval(js)
  end

  def test_proxy_uncloneable
    context = MiniRacer::Context.new()
    expected = { "x" => 42 }
    assert_equal expected, context.eval(<<~JS)
      const o = {x: 42}
      const p = new Proxy(o, {})
      Object.seal(p)
    JS
  end

  def test_promise
    context = MiniRacer::Context.new()
    context.eval <<~JS
      var x = 0;
      async function test() {
        return 99;
      }

      test().then(v => x = v);
    JS

    v = context.eval("x")
    assert_equal(v, 99)
  end

  def test_perform_microtask_checkpoint_returns_nil
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not implement perform_microtask_checkpoint (V8-only)"
    end
    context = MiniRacer::Context.new
    assert_nil(context.perform_microtask_checkpoint)
  end

  def test_perform_microtask_checkpoint_drains_from_callback
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not implement perform_microtask_checkpoint (V8-only)"
    end
    context = MiniRacer::Context.new
    seen = []

    context.attach("note", ->(s) { seen << s })
    context.attach("drain", -> { context.perform_microtask_checkpoint })

    context.eval <<~JS
      Promise.resolve().then(() => note('microtask-fired'));
      note('before-drain');
      drain();
      note('after-drain');
    JS

    assert_equal(%w[before-drain microtask-fired after-drain], seen)
  end

  def test_webassembly
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby does not enable WebAssembly by default"
    end
    context = MiniRacer::Context.new()
    context.eval("let instance = null;")
    filename = File.expand_path("../support/add.wasm", __FILE__)
    context.attach("loadwasm", proc { |_f| File.read(filename).each_byte.to_a })
    context.attach("print", proc { |f| puts f })

    context.eval <<~JS
      WebAssembly
        .instantiate(new Uint8Array(loadwasm()), {
          wasi_snapshot_preview1: {
            proc_exit: function() { print("exit"); },
            args_get: function() { return 0 },
            args_sizes_get: function() { return 0 }
          }
        })
        .then(i => { instance = i["instance"];})
        .catch(e => print(e.toString()));
    JS

    context.pump_message_loop while !context.eval("instance")

    assert_equal(3, context.eval("instance.exports.add(1,2)"))
  end

  class ReproError < StandardError
    def initialize(response)
      super("response said #{response.code}")
    end
  end

  Response = Struct.new(:code)

  def test_exception_objects
    context = MiniRacer::Context.new
    context.attach("repro", lambda { raise ReproError.new(Response.new(404)) })
    assert_raises(ReproError) { context.eval("repro();") }
  end

  def test_timeout
    assert_ruby_script <<~'RUBY'
      context = MiniRacer::Context.new(timeout: 500, max_memory: 20_000_000)
      begin
        context.eval(<<~JS)
          var doit = () => {
            while (true) {}
          }
          doit();
        JS
        abort "expected termination"
      rescue MiniRacer::ScriptTerminatedError
      end
    RUBY
  end

  def test_timeout_discards_queued_microtasks
    skip "CRuby V8 termination regression" unless RUBY_ENGINE == "ruby"

    assert_ruby_script(<<~'RUBY', timeout: 10)
      context = MiniRacer::Context.new(timeout: 500)
      begin
        context.eval(<<~JS)
          globalThis.jobRan = false;
          Promise.resolve().then(function loop() {
            globalThis.jobRan = true;
            Promise.resolve().then(loop);
          });
          while (true) {}
        JS
        raise "expected termination"
      rescue MiniRacer::ScriptTerminatedError
      end

      raise "queued job ran after termination" unless context.eval("jobRan") == false

      context.eval("Promise.resolve().then(() => { jobRan = true; }); 0")
      raise "new Promise job did not run" unless context.eval("jobRan") == true
    RUBY
  end

  def test_optimized_loop_creating_arrays_can_be_stopped
    skip "CRuby V8 termination regression" unless RUBY_ENGINE == "ruby"

    # A V8 bug removes the interrupt check when it optimizes these loops. See
    # v8_global_init for the flag that avoids it.
    assert_ruby_script(<<~'RUBY', timeout: 20)
      # Keeps the second loop small if max_memory fails to stop it.
      MiniRacer::Platform.set_flags!(max_old_space_size: 100)

      begin
        MiniRacer::Context.new(timeout: 500).eval(<<~JS)
          (() => { while (true) new Array(1000).fill(1) })()
        JS
        raise "expected termination"
      rescue MiniRacer::ScriptTerminatedError
      end

      begin
        MiniRacer::Context.new(max_memory: 20_000_000).eval(<<~JS)
          (() => { let a = []; while (true) a.push(new Array(1000).fill(1)) })()
        JS
        raise "expected an out of memory error"
      rescue MiniRacer::V8OutOfMemoryError
      end
    RUBY
  end

  def test_stop_with_queued_microtask_preserves_ruby_exception
    skip "CRuby V8 termination regression" unless RUBY_ENGINE == "ruby"

    context = MiniRacer::Context.new
    context.attach(
      "stopAndRaise",
      proc do
        context.stop
        raise ReproError.new(Response.new(404))
      end
    )

    context.eval(<<~JS)
      function stopWithJob() {
        Promise.resolve().then(() => {});
        stopAndRaise();
      }
      async function stopWithJobAsync() { stopWithJob(); }
    JS

    {
      eval: "stopWithJob()",
      call: "stopWithJob",
      eval_await: "stopWithJobAsync()",
      call_await: "stopWithJobAsync"
    }.each do |method, source|
      error = assert_raises(ReproError) { context.public_send(method, source) }
      assert_equal "response said 404", error.message
      assert_equal 2, context.eval("1 + 1")
    end
  end

  def test_attach_setter_finishes_before_queued_microtask
    skip "CRuby V8 microtask ordering regression" unless RUBY_ENGINE == "ruby"

    context = MiniRacer::Context.new
    context.attach("nestedEval", proc { context.eval("0") })
    context.eval(<<~JS)
      globalThis.events = [];
      Object.defineProperty(globalThis, "hook", { set(_) {
        Promise.resolve().then(() => events.push("job"));
        nestedEval();
        events.push("setter");
      }});
    JS
    context.attach("hook", proc {})
    assert_equal %w[setter job], context.eval("events")
  end

  # Like for any other nested call, see test_nested_sync_call_does_not_consume_stop.
  def test_attach_setter_can_not_rescue_stop_from_nested_eval
    skip "CRuby V8 termination regression" unless RUBY_ENGINE == "ruby"

    context = MiniRacer::Context.new
    context.attach("stopNow", proc { context.stop })
    rescued = false
    context.attach(
      "nestedEval",
      proc do
        context.eval("stopNow(); 1")
      rescue MiniRacer::ScriptTerminatedError
        rescued = true
        2
      end
    )
    context.eval(<<~JS)
      globalThis.events = [];
      Object.defineProperty(globalThis, "hook", { set(_) {
        Promise.resolve().then(() => events.push("job"));
        events.push(nestedEval());
        for (let i = 0; i < 1e6; i++) Math.sqrt(i);
        events.push("done");
      }});
    JS
    assert_raises(MiniRacer::ScriptTerminatedError) do
      context.attach("hook", proc {})
    end
    assert rescued
    refute_includes context.eval("events"), "done"
    assert_equal 2, context.eval("1 + 1")
  end

  def test_attach_setter_rejects_nested_await_before_entering_javascript
    skip "CRuby V8 nested await regression" unless RUBY_ENGINE == "ruby"

    assert_ruby_script(<<~'RUBY', timeout: 10)
      context = MiniRacer::Context.new
      rejected = []
      context.attach("tryNestedAwait", proc do
        { eval_await: "awaitTarget()", call_await: "awaitTarget" }.each do |method, source|
          begin
            context.public_send(method, source)
            raise "expected #{method} to reject nested execution"
          rescue MiniRacer::RuntimeError => error
            raise unless error.message.include?("nested call_await/eval_await is not supported")
            rejected << method
          end
        end
        nil
      end)
      context.eval(<<~JS)
        globalThis.entered = false;
        globalThis.setterFinished = false;
        function awaitTarget() {
          entered = true;
          return new Promise(() => {});
        }
        Object.defineProperty(globalThis, "hook", { set(_) {
          tryNestedAwait();
          setterFinished = true;
        }});
      JS
      context.attach("hook", proc {})
      raise "expected both nested awaits to be rejected" unless rejected == [:eval_await, :call_await]
      raise "nested await ran JavaScript or interrupted the setter" unless context.eval("[entered, setterFinished]") == [false, true]
    RUBY
  end

  def test_pump_recovers_after_rescued_nested_timeout
    skip "CRuby V8 termination regression" unless RUBY_ENGINE == "ruby"

    assert_ruby_script(<<~'RUBY', timeout: 10)
      # pump_message_loop enforces timeout directly. When a nested eval times
      # out, the enclosing pump terminates and flushes any runaway microtasks
      # queued before or inside the nested eval, leaving the context usable.
      [:finite, :before, :inside].each do |queued_job|
        context = MiniRacer::Context.new(timeout: 200)
        timed_out = false
        context.attach("nestedEval", proc do
          source = "while (true) {}"
          if queued_job == :inside
            source = "Promise.resolve().then(function loop() { Promise.resolve().then(loop); }); #{source}"
          end
          begin
            context.eval(source)
          rescue MiniRacer::ScriptTerminatedError
            timed_out = true
          end
          "after"
        end)
        job = queued_job == :before ? "while (true) {}" : "events.push('job')"
        context.eval(<<~JS)
          globalThis.events = [];
          const i32 = new Int32Array(new SharedArrayBuffer(4));
          Atomics.waitAsync(i32, 0, 0).value.then(() => {
            Promise.resolve().then(() => { #{job}; });
            events.push(nestedEval());
          });
          Atomics.notify(i32, 0);
        JS
        pump_terminated = false
        until timed_out
          begin
            context.pump_message_loop
          rescue MiniRacer::ScriptTerminatedError
            pump_terminated = true
            break
          end
          Thread.pass
        end
        raise "expected pump_message_loop to terminate for #{queued_job}" unless pump_terminated && timed_out
        raise "context unusable for #{queued_job}" unless context.eval("1 + 1") == 2
        raise "Promise queue unusable for #{queued_job}" unless context.eval_await("Promise.resolve().then(() => 42)") == 42
      end
    RUBY
  end

  def test_eval_returns_unfrozen_string
    context = MiniRacer::Context.new
    result = context.eval("'Hello George!'")
    assert_equal("Hello George!", result)
    assert_equal(false, result.frozen?)
  end

  def test_call_returns_unfrozen_string
    context = MiniRacer::Context.new
    context.eval('function hello(name) { return "Hello " + name + "!" }')
    result = context.call("hello", "George")
    assert_equal("Hello George!", result)
    assert_equal(false, result.frozen?)
  end

  def test_callback_string_arguments_are_not_frozen
    context = MiniRacer::Context.new
    context.attach("test", proc { |text| text.frozen? })

    frozen = context.eval("test('Hello George!')")
    assert_equal(false, frozen)
  end

  def test_threading_safety
    Thread.new { MiniRacer::Context.new.eval("100") }.join
    GC.start
  end

  def test_thread_kill_waiting_thread_does_not_terminate_active_eval
    assert_ruby_script <<~'RUBY'
      context = MiniRacer::Context.new
      started = Queue.new
      released = false
      context.attach("ready", -> { started << true; nil })
      context.attach("released", -> { released })
      active = Thread.new { context.eval("ready(); while (!released()) {} 42") }
      started.pop

      waiter = Thread.new { context.eval("1 + 1") }
      wait_for_block(waiter)
      waiter.kill
      waiter.join

      # Require the first call to complete normally, rather than checking that
      # it hasn't raised yet and then stopping it ourselves.
      released = true
      abort "active eval did not survive" unless active.value == 42
    RUBY
  end

  def test_dispose_while_callback_is_running
    assert_ruby_script <<~'RUBY'
      context = MiniRacer::Context.new
      started, release = Queue.new, Queue.new
      context.attach("block", -> { started << true; release.pop; 42 })
      active = Thread.new do
        context.eval("block()")
      rescue MiniRacer::RuntimeError, MiniRacer::ContextDisposedError => e
        e
      end

      started.pop
      disposer = Thread.new { context.dispose }
      if RUBY_ENGINE == "truffleruby"
        # TruffleRuby disposes under the same mutex as eval.
        wait_for_block(disposer)
        release << true
        disposer.value
        abort "wrong eval result" unless active.value == 42
      else
        # Native disposal must be able to finish without the callback returning.
        disposer.value
        release << true
        abort "expected disposal error" unless active.value.is_a?(MiniRacer::ContextDisposedError)
      end
    RUBY
  end

  def test_interrupt_and_dispose_during_eval
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    assert_ruby_script <<~'RUBY'
      Thread.report_on_exception = false
      50.times do
        context = MiniRacer::Context.new
        ready = Queue.new
        context.attach("ready", proc { ready << true; nil })
        eval_thread = Thread.new { context.eval("ready(); while (true) {}") rescue nil }
        ready.pop
        wait_for_block(eval_thread, "eval")
        eval_thread.raise("interrupt")
        disposers = 8.times.map { Thread.new { context.dispose } }
        [eval_thread, *disposers].each { |t| t.join(5) or abort "stuck" }
      end
    RUBY
  end

  def test_interrupt_and_dispose_while_v8_reads_callback_result
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    assert_ruby_script <<~'RUBY'
      Thread.report_on_exception = false
      result = "x" * 20_000_000
      20.times do |i|
        context = MiniRacer::Context.new
        requested = Queue.new
        context.attach("cb", proc { requested << true; result })
        eval_thread = Thread.new { context.eval("cb(); 1") rescue nil }
        requested.pop
        # Sweep the native callback-result transfer, which has no Ruby hook.
        sleep 0.0005 * (i % 10)
        eval_thread.raise("interrupt") rescue nil
        context.dispose
        (eval_thread.join(5) rescue true) or abort "stuck"
      end
    RUBY
  end

  def test_interrupt_while_disposing_again
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    assert_ruby_script <<~'RUBY'
      Thread.report_on_exception = false
      interrupt = Class.new(StandardError)
      context = MiniRacer::Context.new
      context.dispose
      200.times do |i|
        started = Queue.new
        thread = Thread.new { started << true; context.dispose }
        started.pop
        # Race the interrupt against the fast native re-dispose path.
        Thread.pass if i.odd?
        thread.raise(interrupt)
        begin
          thread.join
        rescue interrupt
        end
      end
    RUBY
  end

  def test_throw_and_return_from_callback
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    assert_ruby_script <<~'RUBY'
      def return_from_callback(context)
        context.attach("leave", proc { return :returned })
        context.eval("leave()")
      end

      context = MiniRacer::Context.new
      context.attach("leave", proc { throw :done, :thrown })
      context.attach("nested", proc { context.eval("leave()") })
      [
        "leave()",
        "nested()",
        "try { leave() } catch (e) { while (true) {} }"
      ].each do |source|
        result = catch(:done) { context.eval(source) }
        abort "#{source}: #{result.inspect}" unless result == :thrown
        abort "context unusable" unless context.eval("1 + 1") == 2
      end
      result = return_from_callback(context)
      abort result.inspect unless result == :returned
      abort "context unusable" unless context.eval("1 + 1") == 2

      # The other thread runs, and interrupts this one, when the callback ends.
      Thread.report_on_exception = false
      ready = Queue.new
      context.attach("leave", proc { ready << true; throw :done })
      100.times do
        thread = Thread.new { catch(:done) { context.eval("leave()") } }
        ready.pop
        thread.raise("interrupted")
        thread.join rescue nil
        thread = Thread.new { context.eval("1 + 1") }
        abort "context still locked" unless thread.join(5) && thread.value == 2
      end
    RUBY
  end

  def test_throw_in_nested_call_does_not_undo_timeout_or_stop
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    assert_ruby_script <<~'RUBY'
      [{ timeout: 50 }, {}].each do |options|
        context = MiniRacer::Context.new(**options)
        context.attach("leave", proc do
          if options.empty?
            context.stop
          else
            # Let the real watchdog expire in nested JS before throwing out of
            # the callback. Observe the expiration instead of waiting a fixed time.
            begin
              context.eval("while (true) {}")
            rescue MiniRacer::ScriptTerminatedError
            end
          end
          throw :done
        end)
        context.attach("nested", proc { catch(:done) { context.eval("leave()") }; nil })
        begin
          context.eval("nested(); while (true) {}")
          abort "expected ScriptTerminatedError"
        rescue MiniRacer::ScriptTerminatedError
        end
        abort "context unusable" unless context.eval("1 + 1") == 2
      end

      # But without an enclosing call, the stop doesn't end the next one.
      context = MiniRacer::Context.new
      context.attach("leave", proc { context.stop; throw :done, :thrown })
      context.eval(<<~JS)
        Object.defineProperty(globalThis, "hook", { set(value) { leave() } })
        null
      JS
      result = catch(:done) { context.attach("hook", proc {}) }
      abort result.inspect unless result == :thrown
      abort "context unusable" unless context.eval("1 + 1") == 2
    RUBY
  end

  def test_kill_in_callback_during_dispose
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    context = MiniRacer::Context.new
    ready = Queue.new
    blocked = Queue.new
    killed = Queue.new
    disposed = Queue.new
    survived = false
    context.attach(
      "wait",
      proc do
        ready << true
        blocked.pop
      ensure
        killed << true
        disposed.pop(timeout: 10)
      end
    )
    thread =
      Thread.new do
        begin
          context.eval("wait()")
        rescue StandardError
          nil
        end
        survived = true
      end
    assert ready.pop(timeout: 10), "callback did not start"
    thread.kill
    assert killed.pop(timeout: 10), "callback did not start unwinding"
    disposer = Thread.new { context.dispose }
    assert disposer.join(10), "dispose waited for the callback to unwind"
    disposed << true
    assert thread.join(10)
    refute survived
  ensure
    disposed << true if disposed
  end

  def test_dispose_during_nested_eval
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    assert_ruby_script <<~'RUBY'
      500.times do |i|
        context = MiniRacer::Context.new
        ready = Queue.new
        nested_error = nil
        context.attach("ready", -> { ready << true; nil })
        context.attach("nest", proc do
          # Alternate disposal during a callback and after nested calls begin.
          if i.even?
            context.eval("ready()")
          else
            context.eval("1 + 1")
            ready << true
          end
          loop { context.eval("1 + 1") }
        rescue MiniRacer::Error => e
          nested_error = e
          nil
        end)
        thread = Thread.new do
          context.eval("nest()")
        rescue MiniRacer::Error => e
          e
        end
        ready.pop
        context.dispose
        [thread.value, nested_error].each do |e|
          abort e.inspect unless MiniRacer::ContextDisposedError === e
        end
      end
    RUBY
  end

  def test_forking
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby forking is not supported"
    else
      `bundle exec ruby test/test_forking.rb`
      assert false, "forking test failed" if $?.exitstatus != 0
    end
  end

  def test_poison
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby uses some extra JS code when creating/using a Context which seems to trigger the poison"
    end
    context = MiniRacer::Context.new
    context.eval <<~JS
      const f = () => { throw "poison" }
      const d = {get: f, set: f}
      Object.defineProperty(Array.prototype, "0", d)
      Object.defineProperty(Array.prototype, "1", d)
    JS
    assert_equal 42, context.eval("42")
  end

  def test_map
    context = MiniRacer::Context.new
    expected = { "x" => 42, "y" => 43 }
    assert_equal expected, context.eval("new Map([['x', 42], ['y', 43]])")
    if RUBY_ENGINE == "truffleruby"
      # See https://github.com/rubyjs/mini_racer/pull/325#discussion_r1907187166
      expected = [["x", 42], ["y", 43]]
    else
      expected = ["x", 42, "y", 43]
    end
    assert_equal expected,
                 context.eval("new Map([['x', 42], ['y', 43]]).entries()")
    expected = %w[x y]
    assert_equal expected,
                 context.eval("new Map([['x', 42], ['y', 43]]).keys()")
    expected = [[42], [43]]
    assert_equal expected,
                 context.eval("new Map([['x', [42]], ['y', [43]]]).values()")
  end

  def test_regexp_string_iterator
    if RUBY_ENGINE == "truffleruby"
      skip "TruffleRuby supports passing any object between JS and Ruby"
    end
    context = MiniRacer::Context.new
    # TODO(bnoordhuis) maybe detect the iterator object and serialize
    # it as a string or array of strings; problem is there is no V8 API
    # to detect regexp string iterator objects
    expected = {}
    assert_equal expected, context.eval("'abc'.matchAll(/./g)")
  end

  def test_function_property
    context = MiniRacer::Context.new
    expected = { "m" => { 1 => 2, 3 => 4 }, "s" => [5, 7, 11, 13], "x" => 42 }
    script = <<~JS
      ({
        f: () => {},
        m: new Map([[1,2],[3,4]]),
        s: new Set([5,7,11,13]),
        x: 42,
      })
    JS
    assert_equal expected, context.eval(script)
  end

  def test_dates_from_active_support
    require "active_support"
    require "active_support/time"
    ActiveSupport.to_time_preserves_timezone = :zone
    begin
      Time.zone = "UTC"
    rescue TZInfo::DataSourceNotFound
      skip "no timezone data" # happens on the musl buildbots
    end
    time = Time.current
    context = MiniRacer::Context.new
    context.attach("f", proc { time })
    assert_in_delta time.to_f, context.call("f").to_f, 0.001
  end

  def test_string_encoding
    context = MiniRacer::Context.new
    assert_equal "ä", context.eval("'ä'")
    assert_equal "ok", context.eval("'ok'".encode("ISO-8859-1"))
    assert_equal "ok", context.eval("'ok'".encode("ISO8859-1"))
    assert_equal "ok", context.eval("'ok'".encode("UTF-16LE"))
    assert_equal Encoding::UTF_8, context.eval("'ok'").encoding
    assert_equal Encoding::UTF_8, context.eval("'ok\\uD800\\uDC00'").encoding
    if RUBY_ENGINE != "truffleruby"
      # unmatched surrogate pair, cannot be converted by ruby
      assert_equal Encoding::UTF_16LE, context.eval("'ok\\uD800'").encoding
    end
  end

  def test_object_ref
    context = MiniRacer::Context.new
    context.eval("function f(o) { return o }")
    expected = {}
    expected["a"] = expected["b"] = { "x" => 42 }
    actual = context.call("f", expected)
    assert_equal actual, expected
  end

  def test_nonlocal_exit_during_result_decoding
    skip "CRuby result decoding only" unless RUBY_ENGINE == "ruby"

    assert_ruby_script <<~'RUBY'
      class MiniRacer::ScriptError
        def initialize(*)
          throw :decoded, :interrupted
        end
      end
      context = MiniRacer::Context.new
      result = catch(:decoded) { context.eval("new Error('boom')") }
      abort "lost throw" unless result == :interrupted
      abort "context unusable" unless context.eval("6 * 7") == 42
      context.dispose
    RUBY
  end

  def test_error_value_decoding_preserves_the_exception_and_ruby_interrupts
    skip "V8 only" unless RUBY_ENGINE == "ruby"

    assert_ruby_script <<~'RUBY'
      context = MiniRacer::Context.new(capture_error_values: true)
      js = 'throw Object.assign(new Error("original"), {fn: () => 1})'
      marker = MiniRacer::JavaScriptFunction
      marker.define_singleton_method(:new) { raise ArgumentError, "conversion failed" }
      begin
        context.eval(js)
        abort "lost JS error"
      rescue MiniRacer::RuntimeError => e
        raise unless e.message == "Error: original" && e.cause.nil?
        raise if e.error_value_captured?
      end

      marker.define_singleton_method(:new) { throw :done, :interrupted }
      raise unless catch(:done) { context.eval(js) } == :interrupted

      started, release = Queue.new, Queue.new
      marker.define_singleton_method(:new) { started << true; release.pop }
      worker = Thread.new do
        context.eval(js)
      rescue ArgumentError => e
        e.message
      end
      started.pop
      worker.raise(ArgumentError, "interrupted")
      release << true
      raise unless worker.value == "interrupted"
      raise unless context.eval("6 * 7") == 42
      context.dispose
    RUBY
  end

  def test_result_decoding_does_not_trust_redefined_string_methods
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    [nil, ["P", 123]].each { |value| assert_ruby_script <<~RUBY }
        def assert_snapshot_error
          yield
          abort "expected SnapshotError"
        rescue MiniRacer::SnapshotError => e
          abort "bad message" unless e.message.include?("\u{1F600}")
        end

        context = MiniRacer::Context.new
        snapshot = MiniRacer::Snapshot.new("1 + 1")
        size = snapshot.size

        class String
          def to_s(*) = #{value.inspect}
          def encode!(*) = #{value.inspect}
          def encode(*) = #{value.inspect}
        end

        abort "bad result" unless context.eval("1 + 1") == 2
        abort "bad strings" unless context.eval("({a: '\u00E9', b: '\u8A9E'})") == {"a" => "\u00E9", "b" => "\u8A9E"}
        abort "bad heap_stats" unless context.heap_stats[:used_heap_size] > 0
        assert_snapshot_error { MiniRacer::Snapshot.new("throw new Error('\u{1F600}')") }
        assert_snapshot_error { snapshot.warmup!("throw new Error('\u{1F600}')") }
        abort "failed warmup changed the snapshot" unless snapshot.size == size
      RUBY
  end

  def test_removed_constants_are_not_used_after_gc
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    assert_ruby_script <<~'RUBY'
      context = MiniRacer::Context.new
      context.attach("f", proc { Object.new })
      MiniRacer.send(:remove_const, :Binary)
      GC.start
      100_000.times { Object.new }
      begin
        context.eval("f()")
        abort "expected InternalError"
      rescue MiniRacer::InternalError => e
        abort e.message unless e.message == "unsupported type Object"
      end
    RUBY
  end

  def test_termination_exception
    assert_ruby_script <<~'RUBY'
      context = MiniRacer::Context.new
      started = Queue.new
      done = false
      stopper = Thread.new do
        context.stop
        started << true
        until done
          context.stop
          Thread.pass
        end
      end
      started.pop
      begin
        # Repeated stats requests while the other thread calls stop must not abort.
        1_000.times do
          context.heap_stats
          Thread.pass
        end
      ensure
        done = true
        stopper.value
      end
    RUBY
  end

  def test_ruby_exception
    context = MiniRacer::Context.new
    context.attach("test", proc { raise "boom" })
    line = __LINE__ - 1
    actual = context.eval("try { test() } catch (e) { e }")
    assert_equal(actual.class, MiniRacer::ScriptError)
    assert_equal(actual.message, "boom")
    if RUBY_ENGINE == "truffleruby"
      assert_includes(actual.backtrace[0], "#{__FILE__}:#{line}")
      assert_includes(
        actual.backtrace[0],
        "block in MiniRacerTest#test_ruby_exception"
      )
    else
      assert_equal(
        actual.backtrace,
        ["JavaScript Error: boom", "JavaScript at <eval>:1:7"]
      )
    end
  end

  def test_large_javascript_numbers_do_not_wrap
    context = MiniRacer::Context.new

    {
      "Number.MAX_SAFE_INTEGER" => (2**53) - 1,
      "2**62" => 2**62,
      "2**63" => 2**63,
      "-(2**62) - 1024" => -(2**62) - 1024
    }.each do |source, expected|
      result = context.eval(source)
      assert_kind_of Integer, result
      assert_equal expected, result
    end

    context.attach("allow_admin", proc { |uid| [uid, uid < 0] })
    assert_equal [7, false], context.eval("allow_admin(7)")
    assert_equal [2**62, false], context.eval("allow_admin(2**62)")
  end

  def test_large_integer
    [10_000_000_001, -(2**62), -2**63, (2**63) - 1].each do |big_int|
      context = MiniRacer::Context.new
      context.attach("test", proc { big_int })
      result = context.eval("test()")
      assert_equal(result.class, big_int.class)
      assert_equal(result, big_int)
    end
    types = []
    [
      ((2**63) / 1024) - 1,
      (2**63) / 1024,
      (-2**63 / 1024) + 1,
      -2**63 / 1024
    ].each do |big_int|
      context = MiniRacer::Context.new
      context.attach("test", proc { big_int })
      context.attach("type", proc { |arg| types.push(arg) })
      result = context.eval("const t = test(); type(typeof t); t")
      assert_equal(result.class, big_int.class)
      assert_equal(result, big_int)
    end
    assert_equal(types, %w[number bigint number bigint])
  end

  def test_fixnum_bigint_serialization
    [-(2**62), (2**62) - 1].each do |integer|
      context = MiniRacer::Context.new
      context.attach("test", proc { integer })

      assert_equal "bigint", context.eval("typeof test()")
      assert_equal integer.to_s, context.eval("test().toString()")
      assert_equal integer, context.eval("test()")
    end
  end

  def test_large_bigint_serialization_uses_all_packed_limbs
    [
      (2**64) - 1,
      -((2**64) - 1),
      2**64,
      -(2**64),
      (2**128) + (2**64) + 12_345,
      -((2**128) + (2**64) + 12_345),
      2**512,
      -((2**512) + 1),
      (2**1024) + (2**512) + 1,
      -((2**1024) + (2**512) + 1),
      (2**4095) + (2**2048) + 17,
      -((2**4095) + (2**2048) + 17),
      (2**4096) + (2**2048) + 17,
      -((2**4096) + (2**2048) + 17),
      (2**32_768) + (2**16_384) + 17,
      -((2**32_768) + (2**16_384) + 17)
    ].each do |big_int|
      context = MiniRacer::Context.new
      context.attach("test", proc { big_int })

      assert_equal "bigint", context.eval("typeof test()")
      assert_equal big_int.to_s, context.eval("test().toString()")
      assert_equal big_int, context.eval("test()")
    end
  end

  def test_v8_bigint_deserialization_handles_zero_and_large_nested_values
    context = MiniRacer::Context.new
    expected = (2**32_768) + (2**16_384) + 17

    assert_equal 0, context.eval("0n")
    assert_equal((2**64) - 1, context.eval("(2n ** 64n) - 1n"))
    assert_equal expected, context.eval("(2n ** 32768n) + (2n ** 16384n) + 17n")
    assert_equal(
      -expected,
      context.eval("-((2n ** 32768n) + (2n ** 16384n) + 17n)")
    )
    assert_equal [expected],
                 context.eval("[(2n ** 32768n) + (2n ** 16384n) + 17n]")
  end

  def test_bigint_bridge_rejects_values_larger_than_dynamic_limit
    if RUBY_ENGINE == "truffleruby"
      skip "C extension is not used on TruffleRuby"
    end

    context = MiniRacer::Context.new
    max_bigint_bytes = 16 * 1024 * 1024 # BIGINT_MAX_BYTES in the C extension
    first_rejected_bit = max_bigint_bytes * 8
    too_big = 1 << first_rejected_bit
    context.attach("test", proc { too_big })

    error = assert_raises(MiniRacer::InternalError) { context.eval("test()") }
    assert_equal "bigint too big", error.message
    assert_equal 2, context.eval("1 + 1")

    error =
      assert_raises(MiniRacer::RuntimeError) do
        context.eval("1n << #{first_rejected_bit}n")
      end
    assert_equal "bigint too big", error.message
    assert_equal 2, context.eval("1 + 1")
  end

  def test_uint8array_is_converted_to_string
    context = MiniRacer::Context.new
    result = context.eval("new Uint8Array([0, 1, 2, 3])")
    assert_equal "\x00\x01\x02\x03".b, result
  end

  def test_binary_returns_uint8array
    context = MiniRacer::Context.new
    context.attach(
      "create_uint8_array",
      -> { MiniRacer::Binary.new([1, 2, 3, 4].pack("C*")) }
    )

    result = context.eval <<~JS
      var output = create_uint8_array();
      (output instanceof Uint8Array) && Array.from(output).join(",") === "1,2,3,4";
    JS
    assert_equal true, result
  end

  def test_exception_message_encoding
    e = nil
    begin
      MiniRacer::Context.new.eval("throw Error('ä')")
    rescue MiniRacer::RuntimeError => e_
      e = e_
    end
    assert e
    assert_equal(e.message.encoding.to_s, "UTF-8")
  end

  # These run in subprocesses, because the scripts never end if a stop gets lost.
  def assert_termination_script(script, single_threaded: true)
    skip "CRuby V8 termination regression" unless RUBY_ENGINE == "ruby"

    prelude = <<~'RUBY'
      def assert_raises(error)
        yield
      rescue error => e
        e
      else
        raise "expected #{error}"
      end

      def assert_equal(expected, actual)
        return if expected == actual
        raise "expected #{expected.inspect}, got #{actual.inspect}"
      end
    RUBY
    assert_ruby_script(prelude + script, timeout: 20)
    return unless single_threaded
    platform = "MiniRacer::Platform.set_flags!(:single_threaded)\n"
    assert_ruby_script(platform + prelude + script, timeout: 20)
  end

  def test_max_memory_error_does_not_end_the_evaluation_that_frees_memory
    assert_termination_script(<<~'RUBY')
      context = MiniRacer::Context.new(max_memory: 20_000_000)
      context.attach("gc", proc { context.low_memory_notification })
      %i[low_memory_notification heap_snapshot heap_stats].each do |method|
        # Keep a single array over the limit (~24 MB with compressed pointers).
        # Growing it again after OOM depends on when V8 next collects garbage.
        assert_raises(MiniRacer::V8OutOfMemoryError) do
          context.eval("globalThis.big = new Array(6_000_000).fill(1); 0")
        end
        2.times { context.public_send(method) }
        assert_equal 6_000_000, context.eval(<<~JS)
          gc();
          {
            const length = big.length;
            globalThis.big = null;
            length;
          }
        JS
        context.low_memory_notification
        assert_equal 42, context.eval("42")
      end
    RUBY
  end

  def test_max_memory_applies_to_attach
    assert_termination_script(<<~'RUBY')
      context = MiniRacer::Context.new(max_memory: 20_000_000)
      context.eval(<<~JS)
        Object.defineProperty(globalThis, "greedy", { get() {
          const big = [];
          while (true) big.push(new Array(1000).fill(1.5));
        }});
      JS
      assert_raises(MiniRacer::V8OutOfMemoryError) { context.attach("greedy.f", proc {}) }
      assert_equal 2, context.eval("1 + 1")
    RUBY
  end

  # Neither the heap nor the buffer is over the limit on its own.
  def test_max_memory_applies_to_heap_and_buffers_during_attach
    assert_termination_script(<<~'RUBY')
      heap = "Array.from({length: 1500}, () => new Array(1000).fill(1.5))" # 12 MB
      buffer = "new Uint8Array(12e6).fill(1)"
      endless = "while (true) new Array(1000).fill(1)"
      [
        "saved = [#{heap}, #{buffer}]",        # noticed when it's done
        "saved = [#{heap}, #{buffer}]; #{endless}", # noticed by a GC
        "saved = [#{buffer}, #{heap}]; #{endless}"
      ].each do |js|
        context = MiniRacer::Context.new(max_memory: 20_000_000)
        context.eval(<<~JS)
          var saved;
          Object.defineProperty(globalThis, "greedy", { set(_) { #{js} } });
        JS
        assert_raises(MiniRacer::V8OutOfMemoryError) { context.attach("greedy", proc {}) }
        context.eval("saved = null")
        context.low_memory_notification
        assert_equal 2, context.eval("1 + 1")

        # Not if the setter drops the memory again
        next if js.include?("while")
        context.eval("Object.defineProperty(globalThis, 'ok', { set(_) { #{js}; saved = null } }); 0")
        context.attach("ok", proc {})
      end
    RUBY
  end

  def test_stop_during_attach
    assert_termination_script(<<~'RUBY')
      context = MiniRacer::Context.new
      context.attach("stopNow", proc { context.stop })
      context.eval(<<~JS)
        const job = () => { Promise.resolve().then(job) };
        Object.defineProperty(globalThis, "slow", {
          get() { job(); stopNow(); while (true) {} },
          set(_) { stopNow(); while (true) {} }
        });
      JS
      %w[slow.f slow].each do |name|
        assert_raises(MiniRacer::ScriptTerminatedError) { context.attach(name, proc {}) }
        assert_equal 2, context.eval("1 + 1")
      end
    RUBY
  end

  def test_stop_during_nested_attach_ends_the_enclosing_call
    assert_termination_script(<<~'RUBY')
      context = MiniRacer::Context.new
      error = nil
      context.attach("stopNow", proc { context.stop })
      context.attach("attachSlow", proc do
        context.attach("slow", proc {})
      rescue MiniRacer::ScriptTerminatedError => e
        error = e
        nil # JavaScript can't get the exception
      end)
      context.eval(<<~JS)
        Object.defineProperty(globalThis, "slow", {
          set(_) { stopNow(); while (true) {} }
        });
      JS
      assert_raises(MiniRacer::ScriptTerminatedError) do
        context.eval("attachSlow(); while (true) {}")
      end
      raise unless error
      assert_equal 2, context.eval("1 + 1")
    RUBY
  end

  # A stop ends the whole attach, whatever its getter or setter calls.
  def test_stop_in_a_callback_of_a_getter_or_setter_ends_the_attach
    assert_termination_script(<<~'RUBY')
      context = MiniRacer::Context.new
      stop = -> { context.stop }
      nested = nil
      context.attach("nested", proc do
        nested.call
        nil
      rescue MiniRacer::ScriptTerminatedError
        nil
      end)
      context.attach("stopNow", stop)
      context.eval(<<~JS)
        var ran = 0, registry = new FinalizationRegistry(() => { ran++; stopNow(); while (true) {} });
        function job() { ran++; stopNow(); while (true) {} }
        Object.defineProperty(globalThis, "slow", {
          get() { nested(); while (true) {} },
          set(_) { nested(); while (true) {} }
        });
      JS
      [
        -> { stop.call; context.perform_microtask_checkpoint },
        -> { stop.call; context.pump_message_loop },
        -> { stop.call; context.heap_stats },
        -> { context.eval("stopNow(); while (true) {}") },
        -> { context.call("job") },
        lambda do
          context.eval("Promise.resolve().then(job); 0")
          context.perform_microtask_checkpoint
        end,
        lambda do
          context.eval("(() => { for (let i = 0; i < 10; i++) registry.register({}, i) })()")
          before = context.eval("ran")
          100.times do
            context.low_memory_notification
            context.pump_message_loop
            break if context.eval("ran") > before
          end
        end
      ].each do |work|
        nested = work
        %w[slow.f slow].each do |name|
          assert_raises(MiniRacer::ScriptTerminatedError) { context.attach(name, proc {}) }
          assert_equal 2, context.eval("1 + 1")
        end
      end
    RUBY
  end

  def test_timeout_applies_to_attach_getters_and_setters
    assert_termination_script(<<~'RUBY')
      context = MiniRacer::Context.new(timeout: 100)
      context.attach("nested", proc do
        context.eval("while (true) {}")
      rescue MiniRacer::ScriptTerminatedError
        "timeout"
      end)
      context.eval(<<~JS)
        Object.defineProperty(globalThis, "hangGet", { get() { while (true) {} } });
        Object.defineProperty(globalThis, "hangSet", { set(_) { while (true) {} } });
        Object.defineProperty(globalThis, "nestedSet", { set(_) {
          nested();
          while (true) {}
        }});
      JS
      %w[hangGet.f hangSet nestedSet].each do |name|
        assert_raises(MiniRacer::ScriptTerminatedError) { context.attach(name, proc {}) }
        assert_equal 2, context.eval("1 + 1")
      end
    RUBY
  end

  def test_ruby_exception_during_attach
    context = MiniRacer::Context.new
    context.attach("fail", proc { raise ReproError.new(Response.new(404)) })
    context.eval(<<~JS)
      Object.defineProperty(globalThis, "hook", {
        get() { fail() },
        set(_) { fail() }
      });
    JS
    %w[hook.f hook].each do |name|
      error = assert_raises(ReproError) { context.attach(name, proc {}) }
      assert_equal "response said 404", error.message
      assert_equal 2, context.eval("1 + 1")
    end
  end

  # The callback that made the nested call handled the exception. If JavaScript throws the
  # same object again later, there is no Ruby exception for it anymore.
  def test_saved_exception_of_a_nested_call_is_an_ordinary_error
    skip "CRuby callback exceptions only" unless RUBY_ENGINE == "ruby"

    context = MiniRacer::Context.new
    context.attach("fail", proc { raise ReproError.new(Response.new(404)) })
    nested = nil
    context.attach(
      "nested",
      proc do
        nested.call
        "no error"
      rescue ReproError
        "rescued"
      end
    )
    context.eval(<<~JS)
      var saved;
      function save() { try { fail() } catch (e) { saved = e; throw e } }
      Object.defineProperty(globalThis, "saver", { get: save, set: save });
      function rethrow() { if (nested() === "rescued") throw saved }
      Object.defineProperty(globalThis, "hook", { get: rethrow, set: rethrow });
    JS
    [
      -> { context.eval("save()") },
      -> { context.call("save") },
      -> { context.attach("saver", proc {}) },
      -> { context.attach("saver.f", proc {}) }
    ].each do |work|
      nested = work
      [
        -> { context.eval("rethrow()") },
        -> { context.call("rethrow") },
        -> { context.attach("hook", proc {}) },
        -> { context.attach("hook.f", proc {}) }
      ].each do |outer|
        error = assert_raises(MiniRacer::RuntimeError, &outer)
        assert_includes error.message, "response said 404"
      end
    end

    # But one of the same call still is the Ruby exception, whatever happens in between.
    assert_raises(ReproError) { context.eval(<<~JS) }
        try { fail() } catch (e) { nested(); throw e }
      JS
  end

  def test_heap_stats_after_stop_in_callback
    assert_termination_script(<<~'RUBY')
      context = MiniRacer::Context.new
      stats = nil
      context.attach("stopAndMeasure", proc do
        context.stop
        stats = context.heap_stats
      end)
      assert_raises(MiniRacer::ScriptTerminatedError) do
        context.eval("stopAndMeasure(); while (true) {}")
      end
      raise unless stats[:used_heap_size] > 0
      assert_equal 2, context.eval("1 + 1")
    RUBY
  end

  def test_v8_heap_limit_raises_oom_instead_of_crashing
    skip "CRuby V8 only" unless RUBY_ENGINE == "ruby"

    %w[default single].each { |mode| assert_ruby_script(<<~RUBY, timeout: 15) }
        MiniRacer::Platform.set_flags!(:single_threaded) if #{mode.inspect} == "single"
        MiniRacer::Platform.set_flags!(max_old_space_size: 48)

        context = MiniRacer::Context.new
        begin
          context.eval("globalThis.a = []; while (true) a.push(new Array(10_000).fill(1));")
          abort "expected V8OutOfMemoryError"
        rescue MiniRacer::V8OutOfMemoryError
        end
        abort "context did not recover" unless context.eval("globalThis.a = null; 1 + 1") == 2
        context.low_memory_notification
        abort "post-gc eval failed" unless context.eval("2 + 2") == 4
        context.dispose

        begin
          MiniRacer::Snapshot.new("const a = []; while (true) a.push(new Array(10_000).fill(1));")
          abort "expected SnapshotError on OOM"
        rescue MiniRacer::SnapshotError => e
          abort "unexpected snapshot error: \#{e.message}" unless e.message.include?("out of memory")
        end
      RUBY
  end

  def test_max_memory_catches_single_large_pure_heap_allocation
    skip "CRuby V8 only" unless RUBY_ENGINE == "ruby"

    context = MiniRacer::Context.new(max_memory: 10_000_000)
    assert_raises(MiniRacer::V8OutOfMemoryError) do
      context.eval('globalThis.big = "a".repeat(30_000_000); big.indexOf("z")')
    end
    assert_equal 2, context.eval("globalThis.big = null; 1 + 1")
    context.low_memory_notification
    assert_equal 4, context.eval("2 + 2")
  ensure
    context&.dispose
  end

  def test_max_memory_oversized_binary_raises_oom
    skip "CRuby V8 only" unless RUBY_ENGINE == "ruby"

    context = MiniRacer::Context.new(max_memory: 1_000_000)
    context.eval("function take(b) { return b.byteLength }")

    assert_raises(MiniRacer::V8OutOfMemoryError) do
      context.call("take", MiniRacer::Binary.new("x" * 2_000_000))
    end
    assert_equal 2, context.eval("1 + 1")

    # A rejected Binary must not disable subsequent pure-heap max_memory checks.
    assert_raises(MiniRacer::V8OutOfMemoryError) do
      context.eval('globalThis.big = "a".repeat(20_000_000); big.indexOf("z")')
    end
    assert_equal 2, context.eval("globalThis.big = null; 1 + 1")
    context.low_memory_notification

    context.eval("globalThis.kept = new ArrayBuffer(700_000)")
    assert_raises(MiniRacer::V8OutOfMemoryError) do
      context.call("take", MiniRacer::Binary.new("x" * 500_000))
    end
    context.eval("globalThis.kept = null")
    context.low_memory_notification

    context.attach("bigBin", proc { MiniRacer::Binary.new("x" * 2_000_000) })
    assert_raises(MiniRacer::V8OutOfMemoryError) { context.eval("bigBin()") }
    assert_equal 2, context.eval("1 + 1")
  ensure
    context&.dispose
  end

  def test_large_max_memory_raises_v8_heap_size_limit
    skip "CRuby V8 only" unless RUBY_ENGINE == "ruby"

    context = MiniRacer::Context.new(max_memory: 2_000_000_000)
    assert_operator context.heap_stats[:heap_size_limit], :>=, 2_000_000_000
  ensure
    context&.dispose
  end

  def test_snapshot_and_warmup_are_interruptible_and_dispose_temp_context
    skip "CRuby V8 only" unless RUBY_ENGINE == "ruby"

    %w[default single].each { |mode| assert_ruby_script(<<~RUBY, timeout: 15) }
        require "timeout"

        $stdout.sync = true
        puts "mode=#{mode} stage=start"
        MiniRacer::Platform.set_flags!(:single_threaded) if #{mode.inspect} == "single"

        puts "mode=#{mode} stage=snapshot_timeout"
        begin
          Timeout.timeout(0.15) { MiniRacer::Snapshot.new("while (true) {}") }
          abort "Snapshot.new did not time out"
        rescue Timeout::Error
        end

        # FinalizationRegistry infinite loop during Snapshot.new must also interrupt.
        puts "mode=#{mode} stage=snapshot_finalizer_timeout"
        begin
          Timeout.timeout(0.25) do
            MiniRacer::Snapshot.new(<<~JS)
              globalThis.reg = new FinalizationRegistry(() => { while (true) {} });
              (() => { reg.register({}, 1); })();
            JS
          end
          abort "Snapshot.new finalizer did not time out"
        rescue Timeout::Error
        end

        puts "mode=#{mode} stage=warmup_timeout"
        snap = MiniRacer::Snapshot.new("function spin() { while (true) {} }")
        begin
          Timeout.timeout(0.15) { snap.warmup!("spin()") }
          abort "Snapshot#warmup! did not time out"
        rescue Timeout::Error
        end

        puts "mode=#{mode} stage=snapshot_thread_kill"
        thread = Thread.new { MiniRacer::Snapshot.new("while (true) {}") }
        wait_for_block(thread, "initialize")
        thread.kill
        abort "killed Snapshot.new thread did not exit" unless thread.join(3)

        # Verify Snapshot.new and Context.new still work cleanly after interrupts.
        puts "mode=#{mode} stage=post_interrupt_verify"
        ok = MiniRacer::Snapshot.new("var x = 42")
        ctx = MiniRacer::Context.new(snapshot: ok)
        abort "post-interrupt snapshot failed" unless ctx.eval("x") == 42
        ctx.dispose
        puts "mode=#{mode} stage=done"
      RUBY
  end

  def test_error_object_with_unpaired_utf16_surrogate
    skip "CRuby V8 only" unless RUBY_ENGINE == "ruby"

    context = MiniRacer::Context.new
    [
      'new Error("bad\\uD800msg")',
      '(() => { const e = new Error("bad\\uD800msg"); e.stack = "plain"; return e; })()',
      '(() => { const e = new Error("plain"); e.stack = "bad\\uD800stack"; return e; })()'
    ].each do |expr|
      err = context.eval(expr)
      assert_instance_of MiniRacer::ScriptError, err
      assert_equal Encoding::UTF_8, err.message.encoding
      assert err.message.valid_encoding?
      err.backtrace.each do |frame|
        assert_equal Encoding::UTF_8, frame.encoding
        assert frame.valid_encoding?
      end
    end
  ensure
    context&.dispose
  end

  def test_ruby_hash_with_non_object_keys_serializes_as_js_map
    skip "CRuby V8 only" unless RUBY_ENGINE == "ruby"

    context = MiniRacer::Context.new
    context.eval(<<~JS)
      function inspectHash(val) {
        return {
          isMap: val instanceof Map,
          size: val instanceof Map ? val.size : Object.keys(val).length
        };
      }
      function echo(val) { return val; }
    JS

    # Plain String/Symbol/safe-Fixnum hashes stay plain JS objects.
    assert_equal(
      { "isMap" => false, "size" => 3 },
      context.call("inspectHash", { "a" => 1, :b => 2, 3 => 4 })
    )

    # Non-object keys (large Fixnum, Bignum, Float including +/-0.0 and NaN,
    # booleans, nil, Array, Hash) serialize as JS Map.
    big_fixnum = 1 << 55
    bignum = 1 << 100
    mixed = {
      big_fixnum => "big_fixnum",
      bignum => "bignum",
      1.5 => "float",
      0.0 => "zero",
      Float::INFINITY => "inf",
      true => "t",
      false => "f",
      nil => "n",
      [1, 2] => "arr",
      { "k" => "v" } => "obj"
    }
    info = context.call("inspectHash", mixed)
    assert_equal({ "isMap" => true, "size" => mixed.size }, info)
    roundtrip = context.call("echo", mixed)
    assert_equal "big_fixnum", roundtrip[big_fixnum]
    assert_equal "bignum", roundtrip[bignum]
    assert_equal "float", roundtrip[1.5]
    assert_equal "zero", roundtrip[0]
    assert_equal "inf", roundtrip[Float::INFINITY]
    assert_equal "t", roundtrip[true]
    assert_equal "f", roundtrip[false]
    assert_equal "n", roundtrip[nil]
    assert_equal "arr", roundtrip[[1, 2]]
    assert_equal "obj", roundtrip[{ "k" => "v" }]

    # Explicit -0.0 and NaN float keys must not trip V8's CanonicalizeCollectionKey CHECK.
    neg_zero_and_nan = { -0.0 => "neg0", Float::NAN => "nan" }
    assert_equal(
      { "isMap" => true, "size" => 2 },
      context.call("inspectHash", neg_zero_and_nan)
    )
    rt_special = context.call("echo", neg_zero_and_nan)
    assert_equal "neg0", rt_special[0]
    assert_equal "nan",
                 rt_special.find { |k, _| k.is_a?(Float) && k.nan? }&.last

    # Self-referential Hash as key and value.
    cyclic = {}
    cyclic[cyclic] = cyclic
    rt_cyclic = context.call("echo", cyclic)
    assert_equal 1, rt_cyclic.size
    assert_same rt_cyclic, rt_cyclic.keys.first
    assert_same rt_cyclic, rt_cyclic.values.first
  ensure
    context&.dispose
  end

  def test_string_encodings_and_odd_utf16le
    skip "CRuby V8 only" unless RUBY_ENGINE == "ruby"

    context = MiniRacer::Context.new
    context.eval("function echo(s) { return s }")

    # Non-UTF-8/Latin-1/UTF-16LE encodings are transcoded to UTF-8.
    sjis = "こんにちは".encode(Encoding::Shift_JIS)
    utf16be = "こんにちは".encode(Encoding::UTF_16BE)
    assert_equal "こんにちは", context.call("echo", sjis)
    assert_equal "こんにちは", context.call("echo", utf16be)
    assert_equal "こんにちは", context.eval("'こんにちは'".encode(Encoding::Shift_JIS))

    # Odd-length UTF-16LE and invalid encoded strings raise RuntimeError cleanly.
    odd_utf16 = "a".b.force_encoding(Encoding::UTF_16LE)
    bad_sjis = "\xFF".b.force_encoding(Encoding::Shift_JIS)
    [odd_utf16, bad_sjis].each do |bad|
      assert_raises(MiniRacer::RuntimeError) { context.eval(bad) }
      assert_raises(MiniRacer::RuntimeError) { context.call("echo", bad) }
      assert_raises(MiniRacer::RuntimeError) { context.attach(bad, proc {}) }
      assert_raises(MiniRacer::RuntimeError) { MiniRacer::Snapshot.new(bad) }
    end
    assert_equal 2, context.eval("1 + 1")
  ensure
    context&.dispose
  end

  def test_time_subclass_serializes_as_js_date
    sub_time = Class.new(Time)
    t = sub_time.at(1_700_000_000, 123_000)
    context = MiniRacer::Context.new
    context.eval(
      "function checkDate(d) { return [d instanceof Date, d.getTime()] }"
    )
    assert_equal [true, 1_700_000_000_123], context.call("checkDate", t)
  ensure
    context&.dispose
  end

  def test_utf8_ruby_callback_exception_message_in_js
    skip "CRuby V8 only" unless RUBY_ENGINE == "ruby"

    context = MiniRacer::Context.new
    context.attach("failUtf8", proc { raise "café 🚀" })
    context.attach(
      "failLatin1",
      proc { raise "caf\xE9".dup.force_encoding(Encoding::ISO_8859_1) }
    )
    assert_equal "café 🚀",
                 context.eval("try { failUtf8() } catch (e) { e.message }")
    assert_equal "café",
                 context.eval("try { failLatin1() } catch (e) { e.message }")
  ensure
    context&.dispose
  end

  def test_filter_handles_cycles_preserves_builtins_and_filters_callbacks
    skip "CRuby V8 only" unless RUBY_ENGINE == "ruby"

    context = MiniRacer::Context.new

    # Cyclic object, array, Map, and Set containing functions do not stack overflow.
    cyclic_obj = context.eval(<<~JS)
      const o = { a: 1, f() {} };
      o.self = o;
      o;
    JS
    assert_equal 1, cyclic_obj["a"]
    refute cyclic_obj.key?("f")
    assert_same cyclic_obj, cyclic_obj["self"]

    cyclic_arr = context.eval(<<~JS)
      const a = [1, () => {}];
      a.push(a);
      a;
    JS
    assert_equal 1, cyclic_arr[0]
    assert_same cyclic_arr, cyclic_arr[1]

    cyclic_map = context.eval(<<~JS)
      const m = new Map();
      const k = { x: 2, f() {} };
      k.self = k;
      m.set("fn", () => {});
      m.set("self", m);
      m.set(k, 3);
      m;
    JS
    refute cyclic_map.key?("fn")
    assert_same cyclic_map, cyclic_map["self"]
    obj_key = cyclic_map.keys.find { |key| key.is_a?(Hash) }
    assert_equal 2, obj_key["x"]
    refute obj_key.key?("f")
    assert_same obj_key, obj_key["self"]
    assert_equal 3, cyclic_map[obj_key]

    # Built-ins are preserved alongside uncloneable functions.
    builtins = context.eval(<<~JS)
      ({
        fn: () => {},
        d: new Date(1700000000000),
        r: /abc/i,
        ab: new Uint8Array([1, 2, 3]).buffer,
        ta: new Uint8Array([4, 5]),
        err: new Error("boom"),
        errWithFnCause: new Error("x", { cause: () => {} }),
        sabView: new Uint8Array(new SharedArrayBuffer(4)),
        detached: (() => { const b = new ArrayBuffer(4); b.transfer(); return b; })(),
        b: new Boolean(true),
        n: new Number(7),
        s: new String("hi"),
        bi: Object(123n)
      })
    JS
    refute builtins.key?("fn")
    assert_equal Time.at(1_700_000_000), builtins["d"]
    assert_equal "abc", builtins["r"]
    assert_equal "\x01\x02\x03".b, builtins["ab"]
    assert_equal "\x04\x05".b, builtins["ta"]
    assert_instance_of MiniRacer::ScriptError, builtins["err"]
    assert_equal "boom", builtins["err"].message
    assert_equal({}, builtins["errWithFnCause"])
    assert_equal(
      { "0" => 0, "1" => 0, "2" => 0, "3" => 0 },
      builtins["sabView"]
    )
    assert_equal({}, builtins["detached"])
    assert_equal true, builtins["b"]
    assert_equal 7, builtins["n"]
    assert_equal "hi", builtins["s"]
    assert_equal 123, builtins["bi"]

    # Callback arguments containing functions, cycles, and built-ins are filtered too.
    received = nil
    context.attach(
      "recv",
      proc do |x|
        received = x
        "ok"
      end
    )
    assert_equal "ok", context.eval(<<~JS)
      const arg = { a: 1, d: new Date(1700000000000), fn() {} };
      arg.self = arg;
      recv(arg);
    JS
    assert_equal 1, received["a"]
    assert_equal Time.at(1_700_000_000), received["d"]
    refute received.key?("fn")
    assert_same received, received["self"]
  ensure
    context&.dispose
  end

  def test_ruby_hash_js_map_canonical_key_deduplication
    skip "CRuby V8 only" unless RUBY_ENGINE == "ruby"

    context = MiniRacer::Context.new
    context.eval(<<~JS)
      function mapSummary(m) {
        if (!(m instanceof Map)) throw new Error("expected Map");
        return { size: m.size, entries: Array.from(m.entries()) };
      }
      function checkCallbackMap(name) {
        return mapSummary(globalThis[name]());
      }
    JS

    shared = [10, 20]
    cases = {
      "zeroCollision" => [{ 0 => "int", 0.0 => "float" }, 1, [[0, "float"]]],
      "negZeroCollision" => [{ 0 => "int", -0.0 => "neg" }, 1, [[0, "neg"]]],
      "negZeroThenIntCollision" => [
        { -0.0 => "neg", 0 => "int" },
        1,
        [[0, "int"]]
      ],
      "intFloatCollision" => [
        { 1 => "int", 1.0 => "float" },
        1,
        [[1, "float"]]
      ],
      "symStringCollision" => [
        { nil => 0, :name => "sym", "name" => "str" },
        2,
        [[nil, 0], %w[name str]]
      ],
      "encodingCollision" => [
        {
          "é".encode(Encoding::ISO_8859_1) => 1,
          "é".encode(Encoding::UTF_16LE) => 2,
          "é" => 3,
          nil => 0
        },
        2,
        [["é", 3], [nil, 0]]
      ],
      "bigintVsNumberDistinct" => [
        { (2**53) => "bigint", (2**53).to_f => "number" },
        2,
        [[2**53, "bigint"], [2**53, "number"]]
      ],
      "overwrittenSharedRef" => [
        { 0 => shared, 0.0 => "replaced", "ref" => shared },
        2,
        [[0, "replaced"], ["ref", [10, 20]]]
      ]
    }

    cases.each do |name, (hash, expected_size, expected_entries)|
      summary = context.call("mapSummary", hash)
      assert_equal expected_size, summary["size"], "call #{name}"
      assert_equal expected_entries, summary["entries"], "call #{name}"

      context.attach(name, proc { hash })
      cb_summary = context.call("checkCallbackMap", name)
      assert_equal expected_size, cb_summary["size"], "callback #{name}"
      assert_equal expected_entries, cb_summary["entries"], "callback #{name}"
    end

    # Multiple NaN keys collapse into a single JS Map NaN entry (SameValueZero).
    nan_hash = { Float::NAN => "first", (0.0 / 0.0) => "second" }
    summary = context.call("mapSummary", nan_hash)
    assert_equal 1, summary["size"]
    assert summary["entries"][0][0].is_a?(Float) &&
             summary["entries"][0][0].nan?
    assert_equal "second", summary["entries"][0][1]

    context.attach("nanMap", proc { nan_hash })
    cb_nan = context.call("checkCallbackMap", "nanMap")
    assert_equal 1, cb_nan["size"]
    assert_equal "second", cb_nan["entries"][0][1]
  ensure
    context&.dispose
  end

  def test_error_with_function_marker_message_and_stack_does_not_crash
    skip "CRuby V8 only" unless RUBY_ENGINE == "ruby"

    context = MiniRacer::Context.new
    err = context.eval(<<~JS)
      (() => {
        const marker = "\\u0BFFJavaScriptFunction";
        const e = new Error(marker);
        e.stack = marker;
        return e;
      })()
    JS
    assert_instance_of MiniRacer::ScriptError, err
    assert_equal "JS exception", err.message
  ensure
    context&.dispose
  end

  def test_snapshot_disposal_preserves_async_interrupts_and_kills
    skip "CRuby V8 only" unless RUBY_ENGINE == "ruby"

    assert_ruby_script <<~'RUBY'
      base = MiniRacer::Snapshot.new("var x = 1;")
      MyInterrupt = Class.new(StandardError)

      # Sweep interrupt timing across snapshot creation/warmup and disposal.
      # There is no Ruby hook in snapshot disposal. If snapshot_dispose_ensure
      # swallows Thread#raise or Thread#kill, the thread parks after the call.
      [:new, :warmup].each do |op|
        20.times do |i|
          started = Queue.new
          raised = Queue.new
          t = Thread.new do
            started << true
            if op == :new
              MiniRacer::Snapshot.new("var a = new Array(100000).fill(1);")
            else
              base.warmup!("var b = new Array(100000).fill(x);")
            end
            Queue.new.pop
          rescue MyInterrupt
            raised << true
          end
          started.pop
          sleep(0.001 * i)
          t.raise(MyInterrupt, "interrupt #{op} #{i}")
          abort "#{op}/raise #{i}: interrupt was swallowed" unless t.join(10)
          abort "#{op}/raise #{i}: rescue did not run" if raised.empty?
        end

        20.times do |i|
          started = Queue.new
          t = Thread.new do
            started << true
            if op == :new
              MiniRacer::Snapshot.new("var a = new Array(100000).fill(1);")
            else
              base.warmup!("var b = new Array(100000).fill(x);")
            end
            Queue.new.pop
          end
          started.pop
          sleep(0.001 * i)
          t.kill
          abort "#{op}/kill #{i}: kill was swallowed or thread hung" unless t.join(10)
        end
      end

      # Verify MiniRacer.pause succeeds promptly (no leaked undisposed temp contexts).
      MiniRacer.pause(timeout: 5) { true } || abort("pause failed after snapshot interrupts")
    RUBY
  end

  def test_context_initialize_rejects_reentrant_initialization_and_dispose
    skip "CRuby V8 only" unless RUBY_ENGINE == "ruby"

    assert_ruby_script <<~'RUBY'
      source_maps_cls = MiniRacer::Context.const_get(:SourceMaps)
      target = nil
      action = nil
      reentrant_error = nil

      source_maps_cls.prepend(Module.new do
        define_method(:initialize) do
          super()
          if target && action == :reenter
            action = nil
            begin
              target.__send__(:initialize)
            rescue MiniRacer::Error => e
              reentrant_error = e
            end
          elsif target && action == :dispose
            action = nil
            target.dispose
          end
        end
      end)

      # Reentrant initialize on the same allocated Context must be rejected.
      target = MiniRacer::Context.allocate
      action = :reenter
      target.__send__(:initialize, source_maps: true)
      abort "expected reentrant initialize error" unless reentrant_error&.message == "context already initialized"
      abort "context unusable after blocked reentrancy" unless target.eval("1 + 1") == 2
      target.dispose

      # Disposing an allocated Context during SourceMaps.new must abort initialization cleanly.
      target = MiniRacer::Context.allocate
      action = :dispose
      disposed_err = nil
      begin
        target.__send__(:initialize, source_maps: true)
      rescue MiniRacer::ContextDisposedError => e
        disposed_err = e
      end
      abort "expected ContextDisposedError, got #{disposed_err.inspect}" unless disposed_err
    RUBY
  end

  def test_attach_invalid_name_does_not_leak_callback_proc
    skip "CRuby V8 only" unless RUBY_ENGINE == "ruby"

    assert_ruby_script <<~'RUBY'
      ctx = MiniRacer::Context.new
      bad_names = [
        "a".b.force_encoding(Encoding::UTF_16LE),
        "\xFF".b.force_encoding(Encoding::Shift_JIS)
      ]

      marker_klass = Class.new
      bad_names.each do |bad|
        obj = marker_klass.new
        begin
          ctx.attach(bad, proc { obj })
          abort "expected RuntimeError"
        rescue MiniRacer::RuntimeError
        end
      end

      3.times { GC.start(full_mark: true, immediate_sweep: true) }
      remaining = ObjectSpace.each_object(marker_klass).count
      abort "leaked #{remaining} callback objects" unless remaining == 0
      ctx.dispose
    RUBY
  end

  def test_post_oom_pure_heap_recovery_rejects_further_growth
    skip "CRuby V8 only" unless RUBY_ENGINE == "ruby"

    context = MiniRacer::Context.new(max_memory: 10_000_000)
    assert_raises(MiniRacer::V8OutOfMemoryError) do
      context.eval("globalThis.big = new Array(2_000_000).fill(1.1); 0")
    end

    # Continued significant heap allocation without freeing big must still OOM.
    assert_raises(MiniRacer::V8OutOfMemoryError) do
      context.eval("globalThis.more = new Array(500_000).fill(1.1); 0")
    end

    # Repeated smaller allocations must not ratchet the baseline past 1 MiB.
    oom_on_stairstep = false
    begin
      10.times do |i|
        context.eval("globalThis.step#{i} = new Array(50_000).fill(1.1); 0")
      end
    rescue MiniRacer::V8OutOfMemoryError
      oom_on_stairstep = true
    end
    assert oom_on_stairstep,
           "expected repeated post-OOM allocations to trigger OOM"

    # Recovery eval freeing retained references still succeeds.
    assert_equal(
      42,
      context.eval(
        "globalThis.big = null; globalThis.more = null; " \
          "for (let i = 0; i < 10; i++) globalThis['step' + i] = null; 42"
      )
    )
    context.low_memory_notification
    assert_equal 2, context.eval("1 + 1")

    # Repeated OOM/recovery cycles when V8's heap limit is smaller than max_memory.
    assert_ruby_script <<~'RUBY'
      MiniRacer::Platform.set_flags!(max_old_space_size: 32)
      ctx = MiniRacer::Context.new(max_memory: 200_000_000)
      2.times do
        begin
          ctx.eval("globalThis.junk = []; while (true) { junk.push(new Array(20000).fill(1.1)); }")
          abort "expected V8OutOfMemoryError"
        rescue MiniRacer::V8OutOfMemoryError
        end
        abort "recovery failed" unless ctx.eval("globalThis.junk = null; 1 + 1") == 2
        ctx.low_memory_notification
      end
      ctx.dispose
    RUBY
  ensure
    context&.dispose
  end

  def test_snapshot_and_warmup_random_early_timeout_sweep
    skip "CRuby V8 only" unless RUBY_ENGINE == "ruby"

    %w[default single].each { |mode| assert_ruby_script(<<~RUBY, timeout: 30) }
        require "timeout"

        $stdout.sync = true
        MiniRacer::Platform.set_flags!(:single_threaded) if #{mode.inspect} == "single"

        snap = MiniRacer::Snapshot.new("1")

        # Sweep many random 0-20 ms timeouts (floor at 0.1 ms because Timeout.timeout(0)
        # disables the timer) so interrupts land across new_context/restore and script setup.
        40.times do |i|
          delay = 0.0001 + rand * 0.020
          puts "mode=#{mode} stage=warmup iter=\#{i} delay=\#{format("%.4f", delay)}"
          begin
            Timeout.timeout(delay) { snap.warmup!("while (true) {}") }
            abort "warmup iter \#{i} did not time out"
          rescue Timeout::Error
          end
        end

        15.times do |i|
          delay = 0.0001 + rand * 0.020
          puts "mode=#{mode} stage=snapshot_new iter=\#{i} delay=\#{format("%.4f", delay)}"
          begin
            Timeout.timeout(delay) { MiniRacer::Snapshot.new("while (true) {}") }
            abort "Snapshot.new iter \#{i} did not time out"
          rescue Timeout::Error
          end
        end

        puts "mode=#{mode} stage=post_sweep_verify"
        ctx = MiniRacer::Context.new(snapshot: snap)
        abort "snap unusable after warmup sweep" unless ctx.eval("1 + 1") == 2
        ctx.dispose

        ok = MiniRacer::Snapshot.new("var ok = 7")
        ctx = MiniRacer::Context.new(snapshot: ok)
        abort "Snapshot.new unusable after sweep" unless ctx.eval("ok") == 7
        ctx.dispose
      RUBY
  end

  def test_callback_interrupts_cannot_be_caught_by_js_and_keep_context_usable
    skip "CRuby V8 only" unless RUBY_ENGINE == "ruby"

    %w[default single].each { |mode| assert_ruby_script(<<~RUBY, timeout: 20) }
        require "timeout"

        MiniRacer::Platform.set_flags!(:single_threaded) if #{mode.inspect} == "single"

        ctx = MiniRacer::Context.new
        ctx.eval("globalThis.after = false; globalThis.caught = false; globalThis.fin = false;")

        reset = proc do
          ctx.eval("globalThis.after = false; globalThis.caught = false; globalThis.fin = false;")
        end

        assert_not_caught = proc do |label|
          state = ctx.eval("[after, caught, fin]")
          abort "\#{label}: JS ran after interrupt: \#{state.inspect}" unless state == [false, false, false]
          abort "\#{label}: context unusable" unless ctx.eval("1 + 1") == 2
        end

        # 1. Default Timeout during callback: uncatchable in try/catch/finally, straight-line, and Promise.
        ctx.attach("sleepCb", proc { sleep 10 })
        [
          ["timeout_try_catch_finally", "try { sleepCb(); after = true; } catch (e) { caught = true; } finally { fin = true; }"],
          ["timeout_straight_line", "sleepCb(); after = true;"]
        ].each do |label, js|
          reset.call
          begin
            Timeout.timeout(0.05) { ctx.eval(js) }
            abort "\#{label}: expected Timeout::Error"
          rescue Timeout::Error
          end
          assert_not_caught.call(label)
        end

        reset.call
        begin
          Timeout.timeout(0.05) do
            ctx.eval_await(<<~JS)
              Promise.resolve().then(() => { sleepCb(); after = true; }).catch(() => { caught = true; })
            JS
          end
          abort "timeout_promise: expected Timeout::Error"
        rescue Timeout::Error
        end
        assert_not_caught.call("timeout_promise")

        # 2. Interrupt, SignalException, and SystemExit raised directly in callback.
        [
          ["interrupt", Interrupt, proc { raise Interrupt, "ctrl-c" }],
          ["signal_exception", SignalException, proc { raise SignalException.new("TERM") }],
          ["system_exit", SystemExit, proc { exit 7 }]
        ].each do |label, klass, fn|
          ctx.attach("boom", fn)
          reset.call
          err = nil
          begin
            ctx.eval("try { boom(); after = true; } catch (e) { caught = true; } finally { fin = true; }")
            abort "\#{label}: expected \#{klass}"
          rescue klass => e
            err = e
          end
          abort "\#{label}: wrong exit status" if klass == SystemExit && err.status != 7
          assert_not_caught.call(label)

          reset.call
          begin
            ctx.eval_await("Promise.resolve().then(() => { boom(); after = true; }).catch(() => { caught = true; })")
            abort "\#{label}_promise: expected \#{klass}"
          rescue klass
          end
          assert_not_caught.call("\#{label}_promise")
        end

        # 3. Nested callbacks: rescued in outer callback, or propagating through outer JS try/catch.
        ctx.attach("outerRescued", proc do
          begin
            Timeout.timeout(0.05) do
              ctx.eval("try { sleepCb(); after = true; } catch (e) { caught = true; }")
            end
            "unexpected"
          rescue Timeout::Error
            "recovered"
          end
        end)
        reset.call
        res = ctx.eval("outerRescued()")
        abort "nested_rescued: got \#{res.inspect}" unless res == "recovered"
        assert_not_caught.call("nested_rescued")

        ctx.attach("raiseInt", proc { raise Interrupt, "nested int" })
        ctx.attach("outerPropagates", proc do
          ctx.eval("try { raiseInt(); after = true; } catch (e) { caught = true; }")
        end)
        reset.call
        begin
          ctx.eval("try { outerPropagates(); after = true; } catch (e) { caught = true; } finally { fin = true; }")
          abort "nested_propagates: expected Interrupt"
        rescue Interrupt
        end
        assert_not_caught.call("nested_propagates")

        # 4. Catchable Ruby exceptions stay catchable by JS (and still propagate if uncaught).
        [
          [RuntimeError, "std_err", proc { raise RuntimeError, "std_err" }],
          [LoadError, "load_err", proc { raise LoadError, "load_err" }],
          [NotImplementedError, "not_impl", proc { raise NotImplementedError, "not_impl" }],
          [NoMemoryError, "no_mem", proc { raise NoMemoryError, "no_mem" }],
          [SystemStackError, "sys_stack", proc { raise SystemStackError, "sys_stack" }]
        ].each do |klass, msg, fn|
          ctx.attach("catchable", fn)
          got = ctx.eval("try { catchable(); 'missed' } catch (e) { e.message }")
          abort "expected JS to catch \#{klass}, got \#{got.inspect}" unless got == msg
          begin
            ctx.eval("catchable()")
            abort "expected uncaught \#{klass} to propagate to Ruby"
          rescue klass => e
            abort "wrong message for \#{klass}: \#{e.message}" unless e.message == msg
          end
        end

        # Explicit StandardError timeout / Thread#raise(StandardError) stay catchable by JS.
        ctx.attach("explicitTimeout", proc do
          Timeout.timeout(0.02, Timeout::Error) { sleep 10 }
        end)
        got = ctx.eval("try { explicitTimeout(); 'missed' } catch (e) { 'caught:' + e.message }")
        abort "expected explicit Timeout::Error to stay catchable, got \#{got.inspect}" unless got.start_with?("caught:")

        entered = Queue.new
        ctx.attach("waitRaise", proc { entered << true; sleep 10 })
        t = Thread.new do
          ctx.eval("try { waitRaise(); 'missed' } catch (e) { 'caught:' + e.message }")
        end
        entered.pop
        sleep 0.02
        t.raise(StandardError, "async_std")
        got = t.value
        abort "expected Thread#raise(StandardError) to stay catchable, got \#{got.inspect}" unless got == "caught:async_std"

        abort "context unusable at end" unless ctx.eval("2 + 3") == 5
        ctx.dispose
      RUBY

    # Verify real OS signals (SIGINT / SIGTERM) and unrescued exit inside callbacks in isolated subprocesses.
    if Signal.list.key?("INT") && Signal.list.key?("TERM")
      %w[default single].each do |mode|
        %w[INT TERM].each { |sig| assert_ruby_script(<<~RUBY, timeout: 15) }
            MiniRacer::Platform.set_flags!(:single_threaded) if #{mode.inspect} == "single"
            trap(#{sig.inspect}, "DEFAULT")

            ctx = MiniRacer::Context.new
            ctx.eval("globalThis.caught = false; globalThis.after = false;")
            ctx.attach("sendSig", proc { Process.kill(#{sig.inspect}, Process.pid); sleep 1 })

            expected = #{sig.inspect} == "INT" ? Interrupt : SignalException
            begin
              ctx.eval("try { sendSig(); after = true; } catch (e) { caught = true; }")
              abort "expected \#{expected} for SIG#{sig}"
            rescue expected
            end
            state = ctx.eval("[after, caught]")
            abort "SIG#{sig}: JS ran after signal: \#{state.inspect}" unless state == [false, false]
            abort "SIG#{sig}: context unusable" unless ctx.eval("1 + 1") == 2
            ctx.dispose
          RUBY

        stdout, stderr, status = run_ruby_script(<<~RUBY, timeout: 15)
          MiniRacer::Platform.set_flags!(:single_threaded) if #{mode.inspect} == "single"
          ctx = MiniRacer::Context.new
          ctx.attach("bail", proc { exit 42 })
          ctx.eval("try { bail(); } catch (e) { }")
        RUBY
        assert status.is_a?(Process::Status),
               "#{mode}: expected Process::Status, got #{status.inspect}\n#{stdout}\n#{stderr}"
        assert_equal 42,
                     status.exitstatus,
                     "#{mode}: expected exit status 42\n#{stdout}\n#{stderr}"
      end
    end
  end

  def test_ruby_hash_colliding_object_keys_collapse_last_write_wins
    skip "CRuby V8 only" unless RUBY_ENGINE == "ruby"

    context = MiniRacer::Context.new
    context.eval(<<~JS)
      function inspectObj(o) {
        if (o instanceof Map) throw new Error("expected plain object, got Map");
        return { keys: Object.keys(o), entries: Object.entries(o), obj: o };
      }
      function checkCb(name) {
        return inspectObj(globalThis[name]());
      }
    JS

    str_sub =
      Class.new(String) do
        def hash
          object_id
        end

        def eql?(other)
          equal?(other)
        end
      end

    cbi_hash = {}.compare_by_identity
    cbi_hash[+"a"] = 1
    cbi_hash[+"b"] = 2
    cbi_hash[+"a"] = 3

    lying_hash_cls =
      Class.new(Hash) do
        def compare_by_identity?
          false
        end
      end
    lying_hash = lying_hash_cls.new.compare_by_identity
    lying_hash[+"k"] = 10
    lying_hash[+"k"] = 20

    shared = [7, 8]
    cases = {
      "symAndStr" => [{ :a => 1, "a" => 2 }, ["a"], { "a" => 2 }],
      "strAndSym" => [{ "a" => 1, :a => 2 }, ["a"], { "a" => 2 }],
      "orderPreserved" => [
        { :a => 1, :b => 2, "a" => 3 },
        %w[a b],
        { "a" => 3, "b" => 2 }
      ],
      "intAndStr" => [{ 1 => 1, "1" => 2 }, ["1"], { "1" => 2 }],
      "strAndInt" => [{ "1" => 1, 1 => 2 }, ["1"], { "1" => 2 }],
      "intSymStr" => [{ 1 => 1, :"1" => 2, "1" => 3 }, ["1"], { "1" => 3 }],
      "diffEncodings" => [
        {
          "café" => 1,
          "café".encode(Encoding::ISO_8859_1) => 2,
          "café".encode(Encoding::UTF_16LE) => 3,
          "café".encode(Encoding::UTF_16BE) => 4
        },
        ["café"],
        { "café" => 4 }
      ],
      "sjisAndUtf8" => [
        { "こんにちは" => 1, "こんにちは".encode(Encoding::Shift_JIS) => 2 },
        ["こんにちは"],
        { "こんにちは" => 2 }
      ],
      "binaryAndUtf8" => [
        { "café".b => 1, "café" => 2, "a".b => 3, "a" => 4 },
        %w[café a],
        { "café" => 2, "a" => 4 }
      ],
      "invalidUtf8Scrub" => [
        {
          "\xFF".dup.force_encoding(Encoding::UTF_8) => 1,
          "\xFE".dup.force_encoding(Encoding::UTF_8) => 2
        },
        ["\uFFFD"],
        { "\uFFFD" => 2 }
      ],
      "diffEncodingSymbols" => [
        { :é => 1, "é".encode(Encoding::ISO_8859_1).to_sym => 2 },
        ["é"],
        { "é" => 2 }
      ],
      "compareByIdentity" => [cbi_hash, %w[a b], { "a" => 3, "b" => 2 }],
      "lyingHashSubclass" => [lying_hash, ["k"], { "k" => 20 }],
      "stringSubclassUtf8" => [
        { str_sub.new("x") => 1, str_sub.new("x") => 2 },
        ["x"],
        { "x" => 2 }
      ],
      "stringSubclassLatin1" => [
        {
          str_sub.new("é".encode(Encoding::ISO_8859_1)) => 1,
          str_sub.new("é".encode(Encoding::ISO_8859_1)) => 2
        },
        ["é"],
        { "é" => 2 }
      ],
      "overwrittenSharedValue" => [
        { :a => shared, "a" => 99, :b => shared },
        %w[a b],
        { "a" => 99, "b" => [7, 8] }
      ],
      "emptyHash" => [{}, [], {}],
      "singleKey" => [{ a: 1 }, ["a"], { "a" => 1 }]
    }

    cases.each do |name, (hash, expected_keys, expected_obj)|
      res = context.call("inspectObj", hash)
      assert_equal expected_keys, res["keys"], "call keys #{name}"
      assert_equal expected_obj, res["obj"], "call obj #{name}"

      context.attach(name, proc { hash })
      cb_res = context.call("checkCb", name)
      assert_equal expected_keys, cb_res["keys"], "callback keys #{name}"
      assert_equal expected_obj, cb_res["obj"], "callback obj #{name}"
    end
  ensure
    context&.dispose
  end

  def test_snapshot_dup_and_clone
    skip "CRuby V8 only" unless RUBY_ENGINE == "ruby"

    snap = MiniRacer::Snapshot.new("var x = 1; function inc() { return ++x; }")
    duped = snap.dup
    cloned = snap.clone

    refute snap.respond_to?(:initialize_copy)
    assert_equal snap.dump, duped.dump
    assert_equal snap.dump, cloned.dump
    assert_equal snap.size, duped.size
    assert_equal snap.size, cloned.size

    [snap, duped, cloned].each do |s|
      ctx = MiniRacer::Context.new(snapshot: s)
      assert_equal 2, ctx.eval("inc()")
      ctx.dispose
    end

    # Warming up a dup must not mutate the original or clone.
    orig_dump = snap.dump
    duped.warmup!("inc()")
    assert_equal orig_dump, snap.dump
    assert_equal orig_dump, cloned.dump

    ctx_duped = MiniRacer::Context.new(snapshot: duped)
    assert_equal 2, ctx_duped.eval("inc()")
    ctx_duped.dispose

    # Frozen snapshot clone preserves frozen state; clone(freeze: false) and dup do not.
    snap.freeze
    frozen_clone = snap.clone
    unfrozen_clone = snap.clone(freeze: false)
    unfrozen_dup = snap.dup

    assert frozen_clone.frozen?
    refute unfrozen_clone.frozen?
    refute unfrozen_dup.frozen?
    assert_equal orig_dump, frozen_clone.dump
    assert_equal orig_dump, unfrozen_clone.dump
    assert_equal orig_dump, unfrozen_dup.dump
    unfrozen_clone.warmup!("inc()")
    unfrozen_dup.warmup!("inc()")
  end

  def test_idle_stop_does_not_affect_subsequent_calls
    skip "CRuby V8 only" unless RUBY_ENGINE == "ruby"

    fixture = File.expand_path("file.js", __dir__)
    assert_termination_script(<<~RUBY)
      require "tempfile"

      # Stop on a brand new context does nothing.
      fresh = MiniRacer::Context.new
      assert_equal nil, fresh.stop
      assert_equal 1, fresh.eval("1")
      fresh.dispose

      context = MiniRacer::Context.new
      context.eval(<<~JS)
        globalThis.add = (a, b) => a + b;
        globalThis.addAsync = async (a, b) => a + b;
        globalThis.hookTarget = {};
        Object.defineProperty(globalThis.hookTarget, "fn", {
          configurable: true,
          set(v) { this._fn = v; },
          get() { return this._fn; }
        });
      JS

      # Repeated idle stops followed by every kind of Context call.
      calls = [
        ["eval", -> { assert_equal 2, context.eval("1 + 1") }],
        ["call", -> { assert_equal 5, context.call("add", 2, 3) }],
        ["eval_await", -> { assert_equal 7, context.eval_await("Promise.resolve(7)") }],
        [
          "eval_await module",
          -> {
            assert_equal(
              { "x" => 9 },
              context.eval_await("export const x = await Promise.resolve(9)", module: true)
            )
          }
        ],
        ["call_await", -> { assert_equal 11, context.call_await("addAsync", 5, 6) }],
        [
          "attach",
          -> {
            context.attach("idleCb", proc { 13 })
            assert_equal 13, context.eval("idleCb()")
          }
        ],
        [
          "attach setter",
          -> {
            context.attach("hookTarget.fn", proc { 17 })
            assert_equal 17, context.eval("hookTarget.fn()")
          }
        ],
        [
          "perform_microtask_checkpoint",
          -> { assert_equal nil, context.perform_microtask_checkpoint }
        ],
        [
          "pump_message_loop",
          -> {
            r = context.pump_message_loop
            raise "bad pump result: \#{r.inspect}" unless r == true || r == false
          }
        ],
        [
          "heap_stats",
          -> {
            stats = context.heap_stats
            raise "bad heap_stats" unless stats[:used_heap_size] > 0
          }
        ],
        [
          "heap_snapshot",
          -> {
            snap = context.heap_snapshot
            raise "bad heap_snapshot" unless snap.include?("snapshot")
          }
        ],
        [
          "low_memory_notification",
          -> { assert_equal nil, context.low_memory_notification }
        ],
        [
          "load",
          -> {
            assert_equal nil, context.load(#{fixture.inspect})
            assert_equal "world", context.eval("hello")
          }
        ],
        [
          "write_heap_snapshot",
          -> {
            Tempfile.create(%w[mini_racer_idle_stop .heapsnapshot]) do |file|
              context.write_heap_snapshot(file.path)
              raise "empty heap snapshot" if File.size(file.path) == 0
            end
          }
        ]
      ]

      calls.each do |label, fn|
        assert_equal 1, context.eval("1")
        assert_equal nil, context.stop
        assert_equal nil, context.stop
        fn.call
        assert_equal 2, context.eval("1 + 1")
      rescue => e
        raise "\#{label}: \#{e.class}: \#{e.message}"
      end

      # Watchdog thread finishing after a fast script must not fail the next call.
      watchdog = Thread.new { sleep 0.01; context.stop }
      assert_equal 42, context.eval("6 * 7")
      watchdog.value
      assert_equal 42, context.eval("6 * 7")
      context.dispose
    RUBY
  end

  def test_stop_during_call_before_javascript_starts
    skip "CRuby V8 only" unless RUBY_ENGINE == "ruby"

    assert_termination_script(<<~'RUBY')
      # SourceMaps#commit runs after the call owns the context and before the
      # request is even sent to the V8 thread. Stopping there must terminate the
      # call before JavaScript runs and leave subsequent calls healthy.
      source_maps_cls = MiniRacer::Context.const_get(:SourceMaps)
      stop_ctx = nil
      source_maps_cls.prepend(Module.new do
        define_method(:commit) do |name, key|
          if stop_ctx
            ctx = stop_ctx
            stop_ctx = nil
            ctx.stop
          end
          super(name, key)
        end
      end)

      context = MiniRacer::Context.new(source_maps: true)
      context.eval("globalThis.ran = false")

      stop_ctx = context
      assert_raises(MiniRacer::ScriptTerminatedError) do
        context.eval("ran = true; while (true) {}", filename: "pre_eval.js")
      end
      assert_equal false, context.eval("ran")
      assert_equal 2, context.eval("1 + 1")

      stop_ctx = context
      assert_raises(MiniRacer::ScriptTerminatedError) do
        context.eval_await("ran = true; new Promise(() => {})", filename: "pre_await.js")
      end
      assert_equal false, context.eval("ran")
      assert_equal 2, context.eval("1 + 1")
      context.dispose
    RUBY
  end

  def test_stop_while_another_thread_waits_for_context
    skip "CRuby V8 only" unless RUBY_ENGINE == "ruby"

    assert_termination_script(<<~'RUBY')
      context = MiniRacer::Context.new
      ready = Queue.new
      context.attach("ready", proc { ready << true; nil })

      active = Thread.new do
        context.eval("ready(); while (true) {}")
      rescue MiniRacer::ScriptTerminatedError
        :stopped
      end
      ready.pop
      wait_for_block(active, "eval")

      waiter = Thread.new { context.eval("6 * 7") }
      wait_for_block(waiter, "eval")

      # Stopping while |active| owns the context ends |active|, not |waiter|.
      context.stop
      assert_equal :stopped, active.value
      assert_equal 42, waiter.value
      assert_equal 2, context.eval("1 + 1")
      context.dispose
    RUBY
  end

  def test_stop_from_signal_trap_and_with_suspended_fibers
    skip "CRuby V8 only" unless RUBY_ENGINE == "ruby"

    signal_helper = File.expand_path("support/signal_during_eval", __dir__)
    assert_termination_script(<<~RUBY)
      require #{signal_helper.inspect}
      include SignalDuringEval

      context = MiniRacer::Context.new

      # 1. Idle stop inside a trap handler does nothing.
      trapped = false
      prev = Signal.trap(:USR1) do
        context.stop
        trapped = true
      end
      Process.kill(:USR1, Process.pid)
      Thread.pass until trapped
      Signal.trap(:USR1, prev)
      assert_equal 2, context.eval("1 + 1")

      # 2. Active stop inside a trap handler ends the running eval without deadlocking.
      sender = signal_during_eval(context) { context.stop }
      assert_raises(MiniRacer::ScriptTerminatedError) do
        context.eval("\#{WAIT_FOR_SIGNAL}; while (true) {}")
      end
      sender.value
      assert_equal 2, context.eval("1 + 1")

      # 3. Suspended fiber in a callback stopped, then resumed.
      context.attach("pause", proc { Fiber.yield; 1 })
      fiber = Fiber.new do
        context.eval("pause(); while (true) {}")
      rescue MiniRacer::ScriptTerminatedError
        :stopped
      end
      fiber.resume
      context.stop
      assert_equal :stopped, fiber.resume
      assert_equal 2, context.eval("1 + 1")

      # 4. Keep the stopped fiber off the main stack, which GC scans conservatively.
      require "weakref"
      weak = Fiber.new do
        dropped = Fiber.new { context.eval("pause(); while (true) {}") }
        dropped.resume
        context.stop
        WeakRef.new(dropped)
      end.resume
      20.times { GC.start if weak.weakref_alive? }
      raise "stopped fiber was not collected" if weak.weakref_alive?
      assert_equal 2, context.eval("1 + 1")

      # 5. Orphaned fiber (owning thread exited) stopped, then next call runs.
      orphan = Thread.new { Fiber.new { context.eval("pause(); while (true) {}") }.tap(&:resume) }.value
      context.stop
      assert_equal 2, context.eval("1 + 1")
      # Keep orphan referenced until after the next call proves thread-exit cleanup worked.
      raise "orphan unexpectedly dead" unless orphan.alive?
      context.dispose
    RUBY
  end

  def test_stop_racing_with_completion
    skip "CRuby V8 only" unless RUBY_ENGINE == "ruby"

    %w[default single].each { |mode| assert_ruby_script(<<~RUBY, timeout: 60) }
        MiniRacer::Platform.set_flags!(:single_threaded) if #{mode.inspect} == "single"

        [nil, 60_000].each do |timeout|
          context = MiniRacer::Context.new(timeout: timeout)
          context.eval(<<~JS)
            globalThis.id = (x) => x;
            globalThis.idAsync = async (x) => x;
          JS

          go = Queue.new
          done = Queue.new
          stopper = Thread.new do
            while (iter = go.pop)
              # Vary stop timing slightly so stops land before, during, and right after completion.
              Thread.pass if (iter & 3) == 1
              context.stop
              context.stop if (iter & 7) == 0
              done << true
            end
          end

          iterations = 1250
          iterations.times do |i|
            go << i
            begin
              case i % 9
              when 0
                res = context.eval("1 + 1")
                abort "iter \#{i}: bad eval \#{res.inspect}" unless res == 2
              when 1
                res = context.eval("{ let s = 0; for (let k = 0; k < 500; k++) s += k; s }")
                abort "iter \#{i}: bad loop eval \#{res.inspect}" unless res == 124_750
              when 2
                res = context.call("id", i)
                abort "iter \#{i}: bad call \#{res.inspect}" unless res == i
              when 3
                res = context.eval_await("Promise.resolve(42)")
                abort "iter \#{i}: bad eval_await \#{res.inspect}" unless res == 42
              when 4
                res = context.call_await("idAsync", i)
                abort "iter \#{i}: bad call_await \#{res.inspect}" unless res == i
              when 5
                context.attach("racedCb", proc { 1 })
              when 6
                context.perform_microtask_checkpoint
              when 7
                context.pump_message_loop
              when 8
                if (i % 90) == 8
                  snap = context.heap_snapshot
                  abort "iter \#{i}: bad heap_snapshot" unless snap.include?("snapshot")
                elsif i.even?
                  stats = context.heap_stats
                  abort "iter \#{i}: bad heap_stats" unless stats[:used_heap_size] > 0
                else
                  context.low_memory_notification
                end
              end
            rescue MiniRacer::ScriptTerminatedError
              # Allowed when the racing stop landed while the call was in progress.
            end
            done.pop

            # Once the racing stop has finished, the next call must always succeed.
            check = context.eval("1 + 1")
            abort "mode=#{mode} timeout=\#{timeout.inspect} iter=\#{i}: bad follow-up \#{check.inspect}" unless check == 2
          end

          go.close
          stopper.value
          context.dispose
        end
      RUBY
  end

  def test_context_option_errors
    # Unknown keyword raises ArgumentError (Ruby's wording), not MiniRacer::EvalError.
    caught_eval_error = false
    error =
      assert_raises(ArgumentError) do
        begin
          MiniRacer::Context.new(timeot: 1)
        rescue MiniRacer::EvalError
          caught_eval_error = true
        end
      end
    refute caught_eval_error
    assert_equal "unknown keyword: :timeot", error.message

    multi =
      assert_raises(ArgumentError) { MiniRacer::Context.new(foo: 1, bar: 2) }
    assert_equal "unknown keywords: :foo, :bar", multi.message

    # nil is treated as "not set" for optional integer and snapshot options.
    ctx =
      MiniRacer::Context.new(
        timeout: nil,
        max_memory: nil,
        ensure_gc_after_idle: nil,
        marshal_stack_depth: nil,
        snapshot: nil
      )
    assert_equal 2, ctx.eval("1 + 1")
    ctx.dispose

    # 0 remains accepted for integer options.
    ctx_zero =
      MiniRacer::Context.new(
        timeout: 0,
        max_memory: 0,
        ensure_gc_after_idle: 0,
        marshal_stack_depth: 0
      )
    assert_equal 2, ctx_zero.eval("1 + 1")
    ctx_zero.dispose

    # Out-of-range Integers (including Bignums) raise ArgumentError "bad <option>".
    {
      timeout: [-1, 1 << 31, 1 << 70, -(1 << 70)],
      ensure_gc_after_idle: [-1, 1 << 31, 1 << 70, -(1 << 70)],
      max_memory: [-1, (1 << 32) - 1, 1 << 32, 1 << 70, -(1 << 70)],
      marshal_stack_depth: [1 << 70, -(1 << 70)]
    }.each do |opt, values|
      values.each do |val|
        err =
          assert_raises(ArgumentError, "#{opt}: #{val}") do
            MiniRacer::Context.new(**{ opt => val })
          end
        assert_equal "bad #{opt}", err.message
      end
    end

    # Non-Integer values still raise TypeError.
    %i[
      timeout
      ensure_gc_after_idle
      max_memory
      marshal_stack_depth
    ].each do |opt|
      ["100", 1.5, true, false].each do |val|
        assert_raises(TypeError, "#{opt}: #{val.inspect}") do
          MiniRacer::Context.new(**{ opt => val })
        end
      end
    end

    # Option validation runs before any V8 platform/isolate state is initialized.
    assert_ruby_script <<~'RUBY'
      [
        -> { MiniRacer::Context.new(timeot: 1) },
        -> { MiniRacer::Context.new(**{ "timeout" => 1 }) },
        -> { MiniRacer::Context.new(timeout: 1 << 70) },
        -> { MiniRacer::Context.new(max_memory: -1) },
        -> { MiniRacer::Context.new(ensure_gc_after_idle: 1 << 70) },
        -> { MiniRacer::Context.new(marshal_stack_depth: 1 << 70) }
      ].each do |bad|
        begin
          bad.call
          abort "expected ArgumentError"
        rescue ArgumentError
        end
      end

      # Still allowed because V8 was not initialized by any failed Context.new above.
      MiniRacer::Platform.set_flags!(:single_threaded)
      ctx = MiniRacer::Context.new
      abort "context unusable" unless ctx.eval("1 + 1") == 2
      ctx.dispose
    RUBY
  end

  def test_eval_and_call_option_errors
    context = MiniRacer::Context.new
    context.eval(<<~JS)
      globalThis.echo = (x) => x;
      globalThis.echoAsync = async (x) => x;
    JS

    eval_methods = RUBY_ENGINE == "truffleruby" ? %i[eval] : %i[eval eval_await]
    eval_methods.each do |method|
      err =
        assert_raises(ArgumentError) do
          context.public_send(method, "1", timeot: 1)
        end
      assert_equal "unknown keyword: :timeot", err.message

      err2 =
        assert_raises(ArgumentError) do
          context.public_send(method, "1", filename: "a.js", bad: 1)
        end
      assert_equal "unknown keyword: :bad", err2.message

      # Non-Symbol keywords raise ArgumentError and never crash.
      [
        { "filename" => "a.js" },
        { 1 => 2 },
        { Object.new => 1 }
      ].each do |bad_kw|
        non_sym =
          assert_raises(ArgumentError) do
            context.public_send(method, "1", **bad_kw)
          end
        assert_operator non_sym.message, :start_with?, "unknown keyword:"
      end

      # filename: nil remains accepted.
      assert_equal 1, context.public_send(method, "1", filename: nil)
    end

    # load accepts no keywords.
    assert_raises(ArgumentError) do
      context.load(File.expand_path("file.js", __dir__), filename: "x.js")
    end

    # call and call_await pass a trailing hash as a JavaScript argument.
    assert_equal({ "a" => 1, "b" => 2 }, context.call("echo", a: 1, b: 2))
    assert_equal({ "timeot" => 1 }, context.call("echo", { timeot: 1 }))
    unless RUBY_ENGINE == "truffleruby"
      assert_equal(
        { "a" => 1, "b" => 2 },
        context.call_await("echoAsync", a: 1, b: 2)
      )
      assert_equal(
        { "timeot" => 1 },
        context.call_await("echoAsync", { timeot: 1 })
      )
    end
  ensure
    context&.dispose
  end

  def test_attach_preserves_existing_objects_and_functions
    context = MiniRacer::Context.new

    context.attach("a.f", proc { 1 })
    context.attach("a.g", proc { 2 })
    assert_equal [1, 2], context.eval("[a.f(), a.g()]")

    context.attach("Math.foo", proc { 99 })
    assert_equal [99, 7], context.eval("[Math.foo(), Math.max(3, 7)]")

    context.eval(<<~JS)
      var nested = { existing: { keep: 10 }, prim: 2, nilVal: null };
      var nilTop = null;
      function fnTop() { return 5; }
      var nsFn = { fn: function() { return 6; } };
    JS

    context.attach("nested.existing.added", proc { 11 })
    context.attach("nested.prim.added", proc { 12 })
    context.attach("nested.nilVal.added", proc { 13 })
    context.attach("nilTop.added", proc { 14 })
    context.attach("fnTop.helper", proc { 15 })
    context.attach("nsFn.fn.helper", proc { 16 })

    assert_equal(
      [10, 11, 12, 13, 14, 5, 15, 6, 16],
      context.eval(
        "[nested.existing.keep, nested.existing.added(), nested.prim.added(), " \
          "nested.nilVal.added(), nilTop.added(), fnTop(), fnTop.helper(), " \
          "nsFn.fn(), nsFn.fn.helper()]"
      )
    )

    assert_ruby_script <<~'RUBY'
      MiniRacer::Platform.set_flags!(:use_strict)
      ctx = MiniRacer::Context.new
      ctx.attach("strictNs.fn", proc { 42 })
      abort "strict attach failed" unless ctx.eval("strictNs.fn()") == 42
      ctx.dispose
    RUBY
  ensure
    context&.dispose
  end

  def test_caught_callback_exception_does_not_poison_later_errors
    context = MiniRacer::Context.new
    context.attach("boom", proc { raise FooError, "old ruby error" })
    context.eval(
      "function failInCall() { throw new RangeError('call error'); }"
    )

    # Caught callback exception followed by unrelated JS error in the same eval.
    err =
      assert_raises(MiniRacer::RuntimeError) do
        context.eval("try { boom() } catch (e) {} throw new Error('unrelated')")
      end
    assert_equal "Error: unrelated", err.message

    # Caught callback exception followed by unrelated JS error in a later eval.
    assert_equal "caught", context.eval("try { boom() } catch (e) { 'caught' }")
    err2 =
      assert_raises(MiniRacer::RuntimeError) do
        context.eval("throw new TypeError('later')")
      end
    assert_equal "TypeError: later", err2.message

    # Caught callback exception followed by unrelated JS error in a later call.
    assert_equal "caught", context.eval("try { boom() } catch (e) { 'caught' }")
    err3 = assert_raises(MiniRacer::RuntimeError) { context.call("failInCall") }
    assert_equal "RangeError: call error", err3.message

    # Rethrowing the caught callback exception still raises the Ruby exception.
    re =
      assert_raises(FooError) do
        context.eval("try { boom() } catch (e) { throw e }")
      end
    assert_equal "old ruby error", re.message
  ensure
    context&.dispose
  end

  def test_nested_eval_call_attach_and_dispose_in_callback
    context = MiniRacer::Context.new
    context.eval("function add(a, b) { return a + b; }")
    context.attach("nestEval", proc { context.eval("20 + 22") })
    context.attach("nestCall", proc { |a, b| context.call("add", a, b) })
    context.attach(
      "nestAttach",
      proc do
        context.attach("dynamic.fn", proc { 77 })
        context.call("dynamic.fn")
      end
    )
    context.attach(
      "nestDispose",
      proc do
        context.dispose
        "unexpected"
      rescue MiniRacer::RuntimeError => e
        e.message
      end
    )

    assert_equal 42, context.eval("nestEval()")
    assert_equal 9, context.eval("nestCall(4, 5)")
    assert_equal 77, context.eval("nestAttach()")
    assert_match(/busy/i, context.eval("nestDispose()"))
    assert_equal 2, context.eval("1 + 1")

    # Rescued JS exception in nested eval keeps outer eval and context healthy.
    context.attach(
      "nestRescued",
      proc do
        context.eval("throw new Error('inner')")
      rescue MiniRacer::RuntimeError => e
        "rescued: #{e.message}"
      end
    )
    assert_equal "rescued: Error: inner", context.eval("nestRescued()")

    # Unrescued JS and Ruby exceptions leaving a nested call must leave no lock held.
    context.attach("nestThrowJs", proc { context.eval("throw new Error('x')") })
    context.attach("nestThrowRb", proc { context.eval("raiseRb()") })
    context.attach("raiseRb", proc { raise FooError, "nested ruby" })

    assert_raises(MiniRacer::RuntimeError) { context.eval("nestThrowJs()") }
    other1 = Thread.new { context.eval("10 + 1") }
    assert other1.join(5), "lock remained held after nested JS error"
    assert_equal 11, other1.value

    assert_raises(FooError) { context.eval("nestThrowRb()") }
    other2 = Thread.new { context.eval("10 + 2") }
    assert other2.join(5), "lock remained held after nested Ruby error"
    assert_equal 12, other2.value
  ensure
    context&.dispose
  end

  def test_timeout_and_stop_with_nested_eval_and_callbacks
    assert_ruby_script <<~'RUBY'
      # 1. Idle stop does nothing; disposed stop raises ContextDisposedError.
      idle = MiniRacer::Context.new
      abort "idle stop not nil" unless idle.stop.nil?
      abort "eval after idle stop failed" unless idle.eval("1 + 1") == 2
      idle.eval("function f() { return 3; }")
      abort "idle stop 2 not nil" unless idle.stop.nil?
      abort "call after idle stop failed" unless idle.call("f") == 3
      idle.attach("g", proc { 4 })
      abort "attach after idle stop failed" unless idle.eval("g()") == 4
      idle.dispose
      begin
        idle.stop
        abort "expected ContextDisposedError for stop after dispose"
      rescue MiniRacer::ContextDisposedError
      end

      # 2. Timeout AFTER a nested eval returns must still fire (not hang).
      ctx1 = MiniRacer::Context.new(timeout: 150)
      ctx1.attach("nest", proc { ctx1.eval("20 + 22") })
      begin
        ctx1.eval("const v = nest(); if (v !== 42) throw new Error('bad'); while (true) {}")
        abort "expected ScriptTerminatedError after nested eval"
      rescue MiniRacer::ScriptTerminatedError
      end
      ctx1.dispose

      # 3. Timeout DURING a nested eval must terminate and leave no lock held.
      ctx2 = MiniRacer::Context.new(timeout: 150)
      ctx2.attach("nestHang", proc { ctx2.eval("while (true) {}") })
      begin
        ctx2.eval("nestHang()")
        abort "expected ScriptTerminatedError during nested eval"
      rescue MiniRacer::ScriptTerminatedError
      end
      after_thread = Thread.new do
        begin
          ctx2.eval("1 + 1")
        rescue MiniRacer::RuntimeError => e
          e
        end
      end
      abort "lock held after timeout during nested eval" unless after_thread.join(5)
      if RUBY_ENGINE == "truffleruby"
        abort "expected eval after stop error" unless after_thread.value.is_a?(MiniRacer::RuntimeError)
        begin
          ctx2.call("nestHang")
          abort "expected call after stop error"
        rescue MiniRacer::RuntimeError
        end
        begin
          ctx2.attach("afterStop", proc {})
          abort "expected attach after stop error"
        rescue MiniRacer::RuntimeError
        end
      else
        abort "expected reusable context on CRuby" unless after_thread.value == 2
      end
      ctx2.dispose

      # 4. Same-thread stop inside a callback must terminate and leave no lock held.
      ctx3 = MiniRacer::Context.new
      ctx3.attach("stopSelf", proc { ctx3.stop })
      begin
        ctx3.eval("try { stopSelf(); } catch (e) {}")
        abort "expected ScriptTerminatedError for same-thread stop in callback"
      rescue MiniRacer::ScriptTerminatedError
      end
      dispose_thread = Thread.new { ctx3.dispose }
      abort "lock held after same-thread stop" unless dispose_thread.join(5)

      # 5. Cross-thread stop during a callback must terminate cleanly and leave no lock held.
      ctx4 = MiniRacer::Context.new
      entered = Queue.new
      release = Queue.new
      ctx4.attach("snooze", proc do
        entered << true
        if RUBY_ENGINE == "truffleruby"
          sleep 5
        else
          release.pop
        end
        "woke"
      end)
      stopper = Thread.new do
        entered.pop
        sleep 0.05
        ctx4.stop
        release << true unless RUBY_ENGINE == "truffleruby"
      end
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      begin
        ctx4.eval("snooze(); while (true) {}")
        abort "expected ScriptTerminatedError for cross-thread stop during callback"
      rescue MiniRacer::ScriptTerminatedError
      end
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
      abort "cross-thread stop took too long: #{elapsed}" if elapsed > 3
      abort "stopper hung" unless stopper.join(5)
      dispose_thread2 = Thread.new { ctx4.dispose }
      abort "lock held after cross-thread stop" unless dispose_thread2.join(5)
    RUBY
  end

  def test_concurrent_evals_and_errors_leave_no_lock_held
    context = MiniRacer::Context.new
    context.eval("var counter = 0; function inc() { return ++counter; }")
    context.attach("nestedInc", proc { context.call("inc") })
    context.attach("failRb", proc { |i| raise FooError, "rb #{i}" })

    threads =
      6.times.map do |tid|
        Thread.new do
          15.times do |i|
            case i % 4
            when 0
              context.eval("inc()")
            when 1
              context.eval("nestedInc()")
            when 2
              err =
                begin
                  context.eval("throw new Error('js #{tid}-#{i}')")
                  nil
                rescue MiniRacer::RuntimeError => e
                  e
                end
              unless err&.message == "Error: js #{tid}-#{i}"
                raise "expected JS error"
              end
            when 3
              err =
                begin
                  context.eval("failRb(#{i})")
                  nil
                rescue FooError => e
                  e
                end
              raise "expected FooError" unless err&.message == "rb #{i}"
            end
          end
        end
      end
    threads.each(&:value)

    assert_equal 6 * 8, context.eval("counter")

    saved_error =
      assert_raises(MiniRacer::RuntimeError) do
        context.eval("throw new Error('survives dispose')")
      end
    context.dispose
    assert_equal "Error: survives dispose", saved_error.message
    assert_nil saved_error.cause
  ensure
    context&.dispose
  end

  def test_max_memory_warning_on_truffleruby
    skip "TruffleRuby only" unless RUBY_ENGINE == "truffleruby"

    assert_ruby_script <<~'RUBY'
      warnings = []
      MiniRacer.logger = Struct.new(:warnings) do
        def warn(msg)
          warnings << msg
        end
      end.new(warnings)

      c_nil = MiniRacer::Context.new(max_memory: nil)
      c_zero = MiniRacer::Context.new(max_memory: 0)
      abort "unexpected warning for nil/0: #{warnings.inspect}" unless warnings.empty?

      c1 = MiniRacer::Context.new(max_memory: 10_000_000)
      c2 = MiniRacer::Context.new(max_memory: 20_000_000)
      unless warnings.size == 1 && warnings[0].include?("max_memory")
        abort "expected one max_memory warning, got: #{warnings.inspect}"
      end

      [c_nil, c_zero, c1, c2].each(&:dispose)
    RUBY
  end

  def test_js_builtin_and_cyclic_conversions
    context = MiniRacer::Context.new

    # BigInt (JS -> Ruby) and Ruby -> JS integer boundary
    assert_equal 0, context.eval("0n")
    assert_equal 42, context.eval("42n")
    assert_equal(-42, context.eval("-42n"))
    assert_equal 1 << 100, context.eval("1n << 100n")
    assert_equal(-(1 << 100), context.eval("-(1n << 100n)"))

    context.eval("function intType(x) { return [typeof x, String(x)]; }")
    [
      [-(2**53), "bigint"],
      [-(2**53) + 1, "number"],
      [(2**53) - 1, "number"],
      [2**53, "bigint"]
    ].each do |n, expected_type|
      assert_equal [expected_type, n.to_s], context.call("intType", n)
    end

    # Set -> Array (skipping functions, preserving cycles)
    assert_equal [1, "a", 3], context.eval("new Set([1, 'a', 3])")
    assert_equal [1, 3], context.eval("new Set([1, () => {}, 3])")
    cyclic_set = context.eval("const cs = new Set([1]); cs.add(cs); cs")
    assert_equal 1, cyclic_set[0]
    assert_same cyclic_set, cyclic_set[1]

    # RegExp -> source String
    assert_equal "abc", context.eval("/abc/gi")
    assert_equal "(?:)", context.eval("new RegExp('')")

    # ArrayBuffer, DataView, TypedArrays -> binary String (ASCII-8BIT)
    ab_str =
      context.eval(
        "(() => { const b = new ArrayBuffer(4); new Uint8Array(b).set([1, 2, 3, 4]); return b; })()"
      )
    assert_equal "\x01\x02\x03\x04".b, ab_str
    assert_equal Encoding::ASCII_8BIT, ab_str.encoding
    assert_equal "".b, context.eval("new ArrayBuffer(0)")
    assert_equal "\x02\x01\x03\x02".b,
                 context.eval("new Int16Array([258, 515])")
    assert_equal "\x14\x1E".b,
                 context.eval(
                   "new Uint8Array(new Uint8Array([10, 20, 30, 40]).buffer, 1, 2)"
                 )
    assert_equal "\x14\x1E".b,
                 context.eval(
                   "new DataView(new Uint8Array([10, 20, 30, 40]).buffer, 1, 2)"
                 )
    assert_equal "\x00\x00\xC0?".b, context.eval("new Float32Array([1.5])")
    assert_equal "\x01\x00\x00\x00\x00\x00\x00\x00".b,
                 context.eval("new BigInt64Array([1n])")
    assert_equal(
      {},
      context.eval("const db = new ArrayBuffer(4); db.transfer(); db")
    )

    # Boxed primitives
    assert_equal true, context.eval("new Boolean(true)")
    assert_equal false, context.eval("new Boolean(false)")
    assert_equal 7, context.eval("new Number(7)")
    assert_equal 1.5, context.eval("new Number(1.5)")
    assert_equal "hi", context.eval("new String('hi')")
    assert_equal 123, context.eval("Object(123n)")

    # Cyclic object, array, map, shared DAG, and callback argument
    cyclic_obj = context.eval("const co = { a: 1, f() {} }; co.self = co; co")
    assert_equal 1, cyclic_obj["a"]
    refute cyclic_obj.key?("f")
    assert_same cyclic_obj, cyclic_obj["self"]

    cyclic_arr = context.eval("const ca = [1, () => {}]; ca.push(ca); ca")
    assert_equal 1, cyclic_arr[0]
    assert_same cyclic_arr, cyclic_arr[1]

    cyclic_map = context.eval(<<~JS)
      const cm = new Map();
      const ck = { x: 2, f() {} };
      ck.self = ck;
      cm.set("fn", () => {});
      cm.set("self", cm);
      cm.set(ck, 3);
      cm;
    JS
    refute cyclic_map.key?("fn")
    assert_same cyclic_map, cyclic_map["self"]
    obj_key = cyclic_map.keys.find { |k| k.is_a?(Hash) }
    assert_equal 2, obj_key["x"]
    refute obj_key.key?("f")
    assert_same obj_key, obj_key["self"]
    assert_equal 3, cyclic_map[obj_key]

    shared_pair = context.eval("const so = { v: 1 }; [so, so]")
    assert_same shared_pair[0], shared_pair[1]

    received = nil
    context.attach(
      "recvCycle",
      proc do |arg|
        received = arg
        "ok"
      end
    )
    assert_equal "ok",
                 context.eval(
                   "const carg = { a: 1, f() {} }; carg.self = carg; recvCycle(carg)"
                 )
    assert_equal 1, received["a"]
    refute received.key?("f")
    assert_same received, received["self"]
  ensure
    context&.dispose
  end
end
