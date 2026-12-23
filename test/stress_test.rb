# frozen_string_literal: true

require "test_helper"
require "open3"
require "rbconfig"
require "timeout"

# Threads, fibers, forks, garbage collection and hostile scripts.
class MiniRacerStressTest < Minitest::Test
  LIB = File.expand_path("../lib", __dir__)

  def setup
    skip "CRuby only" unless RUBY_ENGINE == "ruby"
  end

  def assert_script(code, timeout: 60)
    output = status = nil
    Timeout.timeout(timeout) do
      output, status =
        Open3.capture2e(
          RbConfig.ruby,
          "-I#{LIB}",
          "-rmini_racer",
          "-rtimeout",
          "-e",
          code
        )
    end
    assert status.success?, "#{status}\n#{output[0, 3000]}"
  end

  def test_ruby_exception_keeps_its_identity_through_javascript
    error = ArgumentError.new("bad")
    context = MiniRacer::Context.new
    context.attach("boom", proc { raise error })
    [
      "boom()",
      "try { boom() } catch (e) { throw e }",
      "(() => { try { boom() } finally {} })()"
    ].each do |source|
      assert_same error, assert_raises(ArgumentError) { context.eval(source) }
    end
  end

  def test_sigint_interrupts_javascript
    assert_script <<~'RUBY'
      context = MiniRacer::Context.new
      Thread.new { sleep 0.2; Process.kill(:INT, Process.pid) }
      begin
        context.eval("for (;;);")
        abort "not interrupted"
      rescue Interrupt
      end
      abort "unusable" unless context.eval("1 + 1") == 2
    RUBY
  end

  def test_exit_while_javascript_runs
    5.times { assert_script <<~'RUBY' }
        Thread.new { MiniRacer::Context.new.eval("for (;;);") }
        Thread.new { loop { MiniRacer::Context.new.eval("1") } }
        sleep 0.05
      RUBY
  end

  def test_many_contexts_on_many_threads
    threads =
      8.times.map do |i|
        Thread.new do
          25.times.map do |j|
            context = MiniRacer::Context.new(timeout: 10_000)
            context.attach("ruby", proc { |n| n + i })
            sum =
              context.eval(
                "let t = 0; for (let k = 0; k < 100; k++) t += ruby(k); t"
              )
            context.dispose if j.odd?
            sum
          end
        end
      end
    threads.each_with_index do |thread, i|
      assert_equal [4950 + (100 * i)], thread.value.uniq
    end
  end

  def test_snapshots_and_contexts_made_at_the_same_time
    assert_script <<~'RUBY'
      work = [-> { MiniRacer::Snapshot.new("var a = [1]").warmup!("a") }, -> { MiniRacer::Context.new.dispose }]
      4.times.map { |i| Thread.new { 60.times { work[i % 2].call } } }.each(&:join)
      snapshot = MiniRacer::Snapshot.load(MiniRacer::Snapshot.new("var a = [1]").dump)
      abort "wrong value" unless MiniRacer::Context.new(snapshot: snapshot).eval("a[0]") == 1
    RUBY
  end

  def test_buffers_in_snapshots
    snapshot =
      MiniRacer::Snapshot.new("var data = new Uint8Array(100_000).fill(7)")
    [{}, { max_memory: 50_000_000 }].each do |options|
      context = MiniRacer::Context.new(snapshot: snapshot, **options)
      assert_equal 700_000, context.eval("data.reduce((a, b) => a + b)")
      assert_equal 500,
                   context.eval(
                     "let n = 0; for (let i = 0; i < 500; i++) n += new Uint8Array(1e6).fill(1)[i]; n"
                   )
    end
  end

  def test_context_moves_between_fibers
    context = MiniRacer::Context.new
    context.attach(
      "pause",
      proc do
        Fiber.yield 1
        2
      end
    )
    fiber = Fiber.new { context.eval("pause()") }
    assert_equal 1, fiber.resume
    assert_equal 3, context.eval("1 + 2")
    assert_equal 2, fiber.resume
  end

  def test_fibers_that_finish_out_of_order
    context = MiniRacer::Context.new
    context.attach(
      "pause",
      proc do
        Fiber.yield
        2
      end
    )
    fibers = 2.times.map { Fiber.new { context.eval("pause()") } }
    fibers.each(&:resume)
    Timeout.timeout(5) do
      fibers.each do |fiber|
        fiber.resume
      rescue MiniRacer::Error
        # The first fiber may not finish before the second.
      end
    end
    assert_equal 3, context.eval("1 + 2")
  end

  def test_deep_values_on_a_fiber
    context = MiniRacer::Context.new
    context.attach("echo", proc { |value| value })
    nest = ->(depth) do
      "{ let a = []; for (let i = 0; i < #{depth}; i++) a = i % 2 ? [a] : { a }; a }"
    end
    Fiber
      .new do
        value = context.eval(nest.(480))
        depth = 0
        depth += 1 while (value = value.is_a?(Hash) ? value["a"] : value[0])
        assert_equal 480, depth
        too_deep = 20_000.times.reduce([]) { |inner, _| [inner] }
        assert_raises(MiniRacer::RuntimeError) do
          context.call("echo", too_deep)
        end
        begin
          context.eval(nest.(20_000))
        rescue MiniRacer::Error
          # The stack size decides whether V8 can return it.
        end
        assert_equal 2, context.eval("1 + 1")
      end
      .resume
  end

  def test_pause_covers_new_contexts_and_snapshots
    done = Queue.new
    threads = nil
    MiniRacer.pause do
      threads = [
        Thread.new { done << MiniRacer::Context.new.eval("1") },
        Thread.new { done << MiniRacer::Snapshot.new("1").size }
      ]
      sleep 0.2
      assert_equal 0, done.size
    end
    threads.each(&:join)
    assert_equal 2, done.size
  end

  def test_fork_hooks_with_many_busy_threads
    assert_script <<~'RUBY', timeout: 120
      MiniRacer::Platform.set_flags!(:single_threaded)
      MiniRacer.install_fork_hooks!(timeout: 30)
      stop = false
      threads = 4.times.map do
        Thread.new do
          until stop
            context = MiniRacer::Context.new
            context.eval("let a = []; for (let i = 0; i < 1e4; i++) a.push({ i })")
            MiniRacer::Snapshot.new("var a = 1") if rand < 0.1
            context.dispose if rand < 0.5
          end
        end
      end
      pids = 40.times.map do
        fork do
          context = MiniRacer::Context.new
          context.eval("let a = []; for (let i = 0; i < 1e5; i++) a.push({ i })")
          context.low_memory_notification
        end
      end
      failed = pids.reject { |pid| Timeout.timeout(60) { Process.wait2(pid).last.success? } }
      stop = true
      threads.each(&:join)
      abort "#{failed.size} children failed" unless failed.empty?
    RUBY
  end

  CONVERSIONS = <<~'RUBY'
    require "json"
    map = { version: 3, sources: ["original.ts"], names: [], mappings: "AAAA,KAAK" }
    source = "throw new Error('x')\n//# sourceMappingURL=data:application/json;base64,#{[JSON.generate(map)].pack("m0")}"
    context = MiniRacer::Context.new(source_maps: true, capture_error_values: true, raise_on_unhandled_rejection: true)
    context.attach("echo", proc { |*values| values })
    context.attach("boom", proc { GC.start; raise ArgumentError, "x" * 50 })
    value = { "a" => [1, 2.5, "é", "語", nil, true, 2**80, { "b" => Time.at(5) }], "c" => MiniRacer::Binary.new("abc") }
    check = lambda do
      abort "echo" unless context.eval("echo('é', [1, { a: 2n ** 70n }], new Date(5))") == ["é", [1, { "a" => 2**70 }], Time.at(0.005r)]
      abort "call" unless context.call("echo", value, "語")[0]["a"] == value["a"]
      begin
        context.eval(source.dup, filename: "bundle.js")
        abort "no error"
      rescue MiniRacer::RuntimeError => e
        abort e.backtrace.inspect unless e.backtrace.first.include?("original.ts:1")
        abort e.error_value.inspect unless e.error_value["message"] == "x"
      end
      begin
        context.eval("Promise.resolve().then(boom); 1")
        abort "no rejection"
      rescue ArgumentError => e
        abort e.message unless e.message == "x" * 50
      end
      exports = context.eval_await("export default () => 1; export const b = await 5", module: true)
      abort exports.inspect unless exports["b"] == 5 && exports["default"].is_a?(MiniRacer::JavaScriptFunction)
    end
  RUBY

  def test_conversions_under_gc_stress
    assert_script(<<~RUBY, timeout: 300)
      #{CONVERSIONS}
      GC.stress = true
      2.times { check.call }
      MiniRacer::Snapshot.new("var a = 1").warmup!("a").dump
      MiniRacer.pause { context.heap_stats }
      context.dispose
    RUBY
  end

  def test_conversions_with_compaction
    skip "GC compaction is not supported" unless GC.respond_to?(:compact)
    assert_script(<<~RUBY, timeout: 120)
      #{CONVERSIONS}
      GC.auto_compact = true
      20.times { check.call; GC.compact }
      GC.verify_compaction_references(expand_heap: true, toward: :empty)
      check.call
    RUBY
  end

  def test_error_value_capture_ignores_changed_builtins
    context = MiniRacer::Context.new(capture_error_values: true, timeout: 5000)
    context.eval("var ran = 0")
    error = assert_raises(MiniRacer::RuntimeError) { context.eval(<<~JS) }
      Object.defineProperty(Object.prototype, "polluted", { get() { ran++ }, configurable: true });
      const error = new Error("m");
      error.good = [new Set([1, 2]), new Map([["a", 1]])];
      Object.setPrototypeOf(error.good[1], new Proxy(Map.prototype, { get() { ran++ } }));
      error.loop = error;
      Array.prototype[Symbol.iterator] = Map.prototype.set = Set.prototype.add = () => { ran++ };
      throw error;
    JS
    value = error.error_value
    assert_equal [[1, 2], { "a" => 1 }], value["good"]
    assert_same value, value["loop"]
    assert_equal 0, context.eval("ran")
  end

  def test_error_values_that_are_too_large_to_capture
    context =
      MiniRacer::Context.new(
        capture_error_values: true,
        timeout: 5000,
        max_memory: 100_000_000
      )
    [
      "throw new Array(4e9)",
      "throw 'a'.repeat(2 ** 28)",
      "throw new Uint8Array(3e7)",
      "let o = {}; for (let i = 0; i < 1e5; i++) o = { o }; throw o",
      "throw Array.from({ length: 2e5 }, () => ({}))"
    ].each do |source|
      error =
        assert_raises(MiniRacer::RuntimeError, source) do
          context.eval("{ #{source} }")
        end
      refute error.error_value_captured?, source
    end
    assert_equal 1, context.eval("1")
  end

  def test_kept_callback_error_outlives_its_ruby_exception
    context = MiniRacer::Context.new
    context.attach("boom", proc { raise ArgumentError, "first" })
    context.attach("other", proc { raise "second" })
    context.eval(
      "var kept; try { boom() } catch (e) { kept = e } try { other() } catch {}"
    )
    error =
      assert_raises(MiniRacer::Error, ArgumentError) do
        context.eval("throw kept")
      end
    assert_includes error.message, "first"
  end
end
