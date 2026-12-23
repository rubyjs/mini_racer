# frozen_string_literal: true

require "test_helper"
require "tempfile"

class MiniRacerErrorValueTest < Minitest::Test
  def teardown
    @context&.dispose
  end

  def test_capture_is_opt_in
    @context = MiniRacer::Context.new
    error = assert_raises(MiniRacer::RuntimeError) { @context.eval("throw 42") }
    assert_nil error.error_value
    refute error.error_value_captured?
  end

  def test_capture_option_requires_a_boolean
    assert_raises(ArgumentError) do
      MiniRacer::Context.new(capture_error_values: "false")
    end
  end

  def test_truffleruby_rejects_capture
    skip "TruffleRuby only" unless RUBY_ENGINE == "truffleruby"

    error =
      assert_raises(MiniRacer::Error) do
        MiniRacer::Context.new(capture_error_values: true)
      end
    assert_includes error.message, "capture_error_values"
  end

  def test_custom_error_is_a_detached_copy_with_the_original_location
    context.eval(<<~JS)
      class ValidationError extends Error {
        constructor() {
          super("bad\\ninput");
          this.name = "ValidationError";
          this.code = "INVALID";
          this.details = { fields: ["email"] };
        }
      }
    JS
    error =
      assert_raises(MiniRacer::RuntimeError) do
        context.eval(
          "const failure = new ValidationError(); throw failure;",
          filename: "user.js"
        )
      end

    assert_equal "ValidationError: bad\ninput", error.message
    assert_match(/user\.js:1:17/, error.backtrace.first)
    assert error.error_value_captured?
    value = error.error_value
    assert_equal "ValidationError", value["name"]
    assert_equal "bad\ninput", value["message"]
    assert_equal context.eval("failure.stack"), value["stack"]
    assert_equal ["email"], value.dig("details", "fields")
    value["details"]["fields"].clear
    assert_equal ["email"], context.eval("failure.details.fields")
    context.eval("failure.code = 'changed'")
    context.dispose
    assert_equal "INVALID", error.error_value["code"]
  end

  def test_cause_aggregate_errors_cycles_and_shared_references
    error = thrown(<<~JS)
      const cause = new TypeError("missing");
      const batch = new AggregateError([cause, cause], "failed", { cause });
      cause.batch = batch;
      throw batch;
    JS
    assert_nil error.cause
    batch = error.error_value
    assert_equal "AggregateError", batch["name"]
    cause = batch["cause"]
    assert_equal "TypeError", cause["name"]
    assert_equal "missing", cause["message"]
    assert_same batch, cause["batch"]
    assert_same cause, batch["errors"][0]
    assert_same cause, batch["errors"][1]
  end

  def test_non_error_throws_including_nil_and_false
    %w[null undefined].each do |source|
      error = thrown("throw #{source}")
      assert error.error_value_captured?
      assert_nil error.error_value
    end
    error = thrown("throw false")
    assert error.error_value_captured?
    assert_equal false, error.error_value
    assert_equal 42, thrown("throw 42").error_value
    assert_equal "oops", thrown("throw 'oops'").error_value
    assert_equal [1, { "a" => 2 }], thrown("throw [1, {a: 2}]").error_value
    assert_equal({ "99999" => 42 }, thrown("throw {99999: 42}").error_value)
  end

  def test_nested_values_use_the_usual_ruby_types
    error = thrown(<<~JS)
      const reason = new RangeError("missing");
      throw {
        bytes: new Uint8Array([0, 255]),
        fields: new Map([[1, new Set([new Date(0), reason])]]),
        reason
      };
    JS
    value = error.error_value
    assert_equal "\x00\xff".b, value["bytes"]
    assert_equal Time.at(0), value.dig("fields", 1, 0)
    assert_same value["reason"], value.dig("fields", 1, 1)
    assert_equal "RangeError", value.dig("reason", "name")
  end

  def test_call_and_promise_rejections
    context.eval(<<~JS)
      function fail(value) { throw { code: value }; }
      async function reject(value) { await null; fail(value); }
    JS
    error = assert_raises(MiniRacer::RuntimeError) { context.call("fail", 1) }
    assert_equal({ "code" => 1 }, error.error_value)
    error =
      assert_raises(MiniRacer::RuntimeError) { context.call_await("reject", 2) }
    assert_equal({ "code" => 2 }, error.error_value)
    error =
      assert_raises(MiniRacer::RuntimeError) do
        context.eval_await("Promise.reject(null)")
      end
    assert error.error_value_captured?
    assert_nil error.error_value
    error =
      assert_raises(MiniRacer::RuntimeError) do
        context.eval_await("await reject(3)", module: true)
      end
    assert_equal({ "code" => 3 }, error.error_value)
  end

  def test_load_captures_the_thrown_value
    Tempfile.create(%w[error_value .js]) do |file|
      file.write("throw {status: 422}")
      file.close
      error = assert_raises(MiniRacer::RuntimeError) { context.load(file.path) }
      assert_equal({ "status" => 422 }, error.error_value)
    end
  end

  def test_capture_skips_accessors_and_does_not_format_stacks_again
    error = thrown(<<~JS)
      let reads = 0, formats = 0;
      Error.prepareStackTrace = () => { formats++; return "custom stack"; };
      const failure = new Error("failed", { cause: new Error("nested") });
      Object.defineProperty(failure, "hidden", {value: 1});
      Object.defineProperty(failure, "unsafe", {
        enumerable: true, get() { reads++; throw new Error("unexpected"); }
      });
      failure.details = {
        get field() { reads++; }, [Symbol("key")]: 2, ["__proto__"]: 3
      };
      throw failure;
    JS
    assert_equal [0, 1], context.eval("[reads, formats]")
    assert_equal "custom stack", error.error_value["stack"]
    assert_equal "nested", error.error_value.dig("cause", "message")
    refute error.error_value.key?("unsafe")
    refute error.error_value.key?("hidden")
    assert_equal({ "__proto__" => 3 }, error.error_value["details"])
  end

  def test_capture_does_not_run_proxy_traps
    error = thrown(<<~JS)
      let calls = 0;
      function trap() { calls++; throw new Error("unexpected"); }
      const proxy = new Proxy({}, {
        get: trap, getPrototypeOf: trap, ownKeys: trap, getOwnPropertyDescriptor: trap
      });
      throw Object.assign(new Error("original"), { proxy });
    JS
    assert_equal "Error: original", error.message
    assert_equal 0, context.eval("calls")
    refute error.error_value.key?("proxy")
  end

  def test_capture_failure_preserves_the_original_exception
    [
      "new Date(NaN)",
      "new Map([[{}, 1]])",
      "new SharedArrayBuffer(8)",
      "Array.from({length: 200}).reduce(x => [x], 0)"
    ].each do |value|
      error =
        thrown("throw Object.assign(new Error('original'), {data: #{value}})")
      assert_equal "Error: original", error.message
      assert_nil error.cause
      assert_match(/JavaScript at <eval>:1:/, error.backtrace.first)
      assert_nil error.error_value
      refute error.error_value_captured?
      assert_equal 42, thrown("throw 42").error_value
    end
  end

  def test_ruby_exceptions_and_returned_errors_are_unchanged
    original = ArgumentError.new("from Ruby")
    context.attach("fail", -> { raise original })
    assert_same original,
                assert_raises(ArgumentError) { context.eval("fail()") }
    returned = context.eval("new Error('returned')")
    assert_instance_of MiniRacer::ScriptError, returned
    refute returned.error_value_captured?
    assert_nil returned.error_value
  end

  def test_only_javascript_failures_carry_a_value
    missing = assert_raises(MiniRacer::RuntimeError) { context.call("missing") }
    refute missing.error_value_captured?
    unsupported =
      assert_raises(MiniRacer::RuntimeError) do
        context.eval_await('import "missing"', module: true)
      end
    refute unsupported.error_value_captured?

    context.attach("nested", -> { context.eval("throw {code: 42}") })
    assert_equal({ "code" => 42 }, thrown("nested()").error_value)
    context.attach("nestedAwait", -> { context.eval_await("42") })
    refute thrown("nestedAwait()").error_value_captured?
  end

  def test_parse_errors_and_termination_have_no_value
    skip "V8 only" unless RUBY_ENGINE == "ruby"
    @context = MiniRacer::Context.new(capture_error_values: true, timeout: 100)
    parse = assert_raises(MiniRacer::ParseError) { context.eval("const =") }
    refute parse.error_value_captured?
    assert_nil parse.error_value
    stopped =
      assert_raises(MiniRacer::ScriptTerminatedError) do
        context.eval("while (true) {}")
      end
    refute stopped.error_value_captured?
    assert_nil stopped.error_value
    assert_equal 1, thrown("throw 1").error_value
  end

  private

  def context
    skip "V8 only" unless RUBY_ENGINE == "ruby"
    @context ||= MiniRacer::Context.new(capture_error_values: true)
  end

  def thrown(source)
    assert_raises(MiniRacer::RuntimeError) { context.eval(source) }
  end
end
