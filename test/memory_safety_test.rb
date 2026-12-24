# frozen_string_literal: true

require "rbconfig"
require "tempfile"
require "test_helper"

# Ruby code that must not be able to crash or hang the process, or make one
# call return the result of another. Every script runs in its own process.
class MiniRacerMemorySafetyTest < Minitest::Test
  PRELUDE = <<~'RUBY'
    # A call returns its own result or raises, but never something else.
    def check(expected, actual)
      return if expected === actual || MiniRacer::Error === actual
      raise "expected #{expected.inspect}, got #{actual.inspect}"
    end

    # Leaves enumerators for the GC that are suspended in a callback.
    def drop_suspended_enumerators(count)
      count.times do
        context = MiniRacer::Context.new
        values =
          Enumerator.new do |y|
            context.attach("emit", proc { |value| y << value })
            context.eval("emit(1); emit(2)")
          end
        check(1, values.next)
      end
    end

    def recurse(n)
      return 0 if n.zero?
      [n].sort_by { recurse(n - 1); [n].map { |x| x.to_s * 3 }; 0 }.size
    end
  RUBY

  def assert_script(script, modes: %i[default single_threaded], timeout: 20)
    skip "memory safety tests are only for CRuby" unless RUBY_ENGINE == "ruby"

    failures = modes.filter_map { |mode| script_failure(script, mode, timeout) }
    assert failures.empty?, failures.join("\n")
  end

  def script_failure(script, mode, timeout)
    file = Tempfile.new(%w[mini_racer_memory_safety .rb])
    log = Tempfile.new(%w[mini_racer_memory_safety .log])
    file.write(<<~RUBY)
      $LOAD_PATH.unshift #{File.expand_path("../lib", __dir__).inspect}
      require "mini_racer"

      #{"MiniRacer::Platform.set_flags!(:single_threaded)" if mode == :single_threaded}
      #{PRELUDE}
      #{script}
    RUBY
    file.close

    pid =
      Process.spawn(
        RbConfig.ruby,
        file.path,
        %i[out err] => log.path,
        :rlimit_core => 0
      )
    waiter = Process.detach(pid)
    # Only SIGKILL ends a script that is stuck in a signal trap.
    hung = !waiter.join(timeout) && Process.kill("KILL", pid)
    status = waiter.value
    return if status.success?

    <<~MSG
      #{mode} mode: #{hung ? "hung for #{timeout} seconds" : status.inspect}
      #{log.read.lines.first(12).join}
    MSG
  ensure
    file&.unlink
    log&.close!
  end

  # Ruby frees a suspended fiber without running its ensure blocks, but the list
  # of operations that MiniRacer.pause waits for has a pointer to its stack. An
  # enumerator that gets the same stack adds that same address again, which
  # makes the list endless.
  def test_call_returns_after_suspended_enumerators_were_collected
    assert_script <<~'RUBY'
      context = MiniRacer::Context.new
      context.attach("f", proc do
        4.times { drop_suspended_enumerators(10); GC.start }
        "done"
      end)
      check("done", context.eval("f()"))
    RUBY
  end

  # Here other code overwrites the stacks.
  def test_pause_after_suspended_enumerators_were_collected
    assert_script <<~'RUBY'
      drop_suspended_enumerators(60)
      4.times { GC.start }
      200.times { Fiber.new { recurse(60) }.resume }
      # The thread that used the enumerators would stop at the first of them.
      check(:paused, Thread.new { MiniRacer.pause(timeout: 5) { :paused } }.value)
    RUBY
  end

  def test_fibers_in_callbacks_of_one_context_get_their_own_results
    assert_script <<~'RUBY'
      context = MiniRacer::Context.new
      context.attach("f", proc { Fiber.yield; 1 })
      context.attach("g", proc { Fiber.yield; 2 })
      results = {}
      a = Fiber.new { results[:a] = (context.eval("'a' + f()") rescue $!) }
      b = Fiber.new { results[:b] = (context.eval("'b' + g()") rescue $!) }
      a.resume
      b.resume
      a.resume
      b.resume if b.alive?
      check("a1", results[:a])
      check("b2", results[:b])
    RUBY
  end

  # The error message of the attach call is a String, but the eval call takes it
  # for an Array and uses the bytes that JavaScript picked as a pointer.
  def test_fibers_in_callbacks_of_one_context_do_not_corrupt_memory
    assert_script <<~'RUBY'
      context = MiniRacer::Context.new
      context.attach("f", proc { Fiber.yield; 1 })
      context.attach("g", proc { Fiber.yield; 2 })
      context.eval(<<~'JS')
        var o = {}
        Object.defineProperty(o, "x", {
          set(v) { g(); throw new Error("HGFEDC\0\0") }
        })
      JS
      result = nil
      a = Fiber.new { result = (context.eval("f()") rescue $!) }
      b = Fiber.new { context.attach("o.x", proc { 3 }) rescue $! }
      a.resume
      b.resume
      a.resume
      check(1, result)
    RUBY
  end

  def test_signal_trap_uses_a_context_that_runs_javascript
    assert_script <<~'RUBY'
      context = MiniRacer::Context.new
      stats = nil
      trap("USR1") { stats = (context.heap_stats rescue $!) }
      Thread.new { sleep 0.2; Process.kill("USR1", $$) }
      js = "var t = Date.now(); while (Date.now() - t < 1000); 'done'"
      check("done", context.eval(js))
      sleep 0.01 until stats # the signal can be late on a busy machine
      check(Hash, stats)
    RUBY
  end

  # In these two the JavaScript ends before the trap uses the context.
  def test_signal_trap_gets_its_own_result
    assert_script <<~'RUBY'
      context = MiniRacer::Context.new
      result = nil
      trap("USR1") { sleep 0.8; result = (context.eval("'trap'") rescue $!) }
      Thread.new { sleep 0.1; Process.kill("USR1", $$) }
      js = "var t = Date.now(); while (Date.now() - t < 400); 'done'"
      check("done", context.eval(js))
      sleep 0.01 until result
      check("trap", result)
    RUBY
  end

  # heap_stats gets the Array that was meant for eval, and uses it as a Hash.
  def test_signal_trap_does_not_corrupt_memory
    assert_script <<~'RUBY'
      context = MiniRacer::Context.new
      stats = nil
      trap("USR1") { sleep 0.8; stats = (context.heap_stats rescue $!) }
      Thread.new { sleep 0.1; Process.kill("USR1", $$) }
      js = "var t = Date.now(); while (Date.now() - t < 400); 'done'"
      check("done", context.eval(js))
      sleep 0.01 until stats
      check(Hash, stats)
    RUBY
  end

  # V8 looks up the bounds of the thread's stack, but in this mode its
  # initialization runs on the stack of the fiber.
  def test_single_threaded_context_from_a_fiber
    assert_script <<~'RUBY', modes: %i[single_threaded]
      check(2, Fiber.new { MiniRacer::Context.new.eval("1 + 1") }.resume)
    RUBY
  end

  def test_single_threaded_snapshot_from_a_fiber
    assert_script <<~'RUBY', modes: %i[single_threaded]
      snapshot = Fiber.new { MiniRacer::Snapshot.new("var a = 1") }.resume
      check(1, MiniRacer::Context.new(snapshot: snapshot).eval("a"))
    RUBY
  end

  # The flag is in KiB, and V8 runs on threads with a stack of 2 MiB.
  def test_stack_size_flag_that_exceeds_the_thread_stack
    assert_script <<~'RUBY'
      MiniRacer::Platform.set_flags!(stack_size: 4000)
      js = "(function f(n) { return f(n + 1) + 1 })(0)"
      check(MiniRacer::RuntimeError, (MiniRacer::Context.new.eval(js) rescue $!))
    RUBY
  end

  # Ruby computes the hash of a shared array again for every reference to it.
  def test_timeout_applies_to_map_with_nested_array_keys
    assert_script <<~'RUBY', modes: %i[default]
      context = MiniRacer::Context.new(timeout: 100)
      context.eval(<<~JS) rescue check(MiniRacer::Error, $!)
        let a = []
        for (let i = 0; i < 32; i++) a = [a, a]
        new Map([[a, 1]])
      JS
    RUBY
  end

  # The length of the message is truncated to a negative int.
  def test_callback_exception_message_over_2_gib
    unless ENV["BIG_MEMORY_TESTS"]
      skip "needs over 4 GiB, set BIG_MEMORY_TESTS=1"
    end
    assert_script <<~'RUBY', modes: %i[default], timeout: 120
      context = MiniRacer::Context.new
      context.attach("f", proc { raise "x" * (2**31 + 10) })
      context.eval("try { f() } catch (e) {}") rescue check(MiniRacer::Error, $!)
      check(2, context.eval("1 + 1"))
    RUBY
  end

  def test_pause_succeeds_after_suspended_enumerators_collected
    assert_script <<~'RUBY'
      drop_suspended_enumerators(40)
      4.times { GC.start }
      200.times { Fiber.new { recurse(60) }.resume }

      r1 = MiniRacer.pause(timeout: 5) { :paused }
      raise "same-thread pause failed: #{r1.inspect}" unless r1 == :paused

      r2 = Thread.new { MiniRacer.pause(timeout: 5) { :paused } }.value
      raise "other-thread pause failed: #{r2.inspect}" unless r2 == :paused

      val = MiniRacer::Context.new.eval("1 + 1")
      raise "expected 2, got #{val.inspect}" unless val == 2
    RUBY
  end

  def test_out_of_order_fibers_exact_results_and_dispose
    assert_script <<~'RUBY'
      context = MiniRacer::Context.new
      context.attach("f", proc { Fiber.yield; 1 })
      context.attach("g", proc { Fiber.yield; 2 })
      results = {}
      a = Fiber.new { results[:a] = context.eval("'a' + f()") }
      b = Fiber.new { results[:b] = (context.eval("'b' + g()") rescue $!) }
      a.resume
      b.resume
      a.resume
      b.resume

      raise "expected 'a1', got #{results[:a].inspect}" unless results[:a] == "a1"
      unless MiniRacer::RuntimeError === results[:b] &&
               results[:b].message.include?("returned first")
        raise "expected ended RuntimeError, got #{results[:b].inspect}"
      end
      val = context.eval("1 + 1")
      raise "expected 2, got #{val.inspect}" unless val == 2
      context.dispose

      # Also when the ended fiber is never resumed.
      context2 = MiniRacer::Context.new
      context2.attach("f", proc { Fiber.yield; 1 })
      context2.attach("g", proc { Fiber.yield; 2 })
      outer = nil
      a2 = Fiber.new { outer = context2.eval("'a' + f()") }
      b2 = Fiber.new { context2.eval("'b' + g()") }
      a2.resume
      b2.resume
      a2.resume
      raise "expected 'a1', got #{outer.inspect}" unless outer == "a1"
      val2 = context2.eval("1 + 1")
      raise "expected 2, got #{val2.inspect}" unless val2 == 2
      context2.dispose
    RUBY
  end

  def test_out_of_order_fibers_three_levels
    assert_script <<~'RUBY'
      context = MiniRacer::Context.new
      context.attach("f", proc { Fiber.yield; 1 })
      context.attach("g", proc { Fiber.yield; 2 })
      context.attach("h", proc { Fiber.yield; 3 })
      results = {}
      a = Fiber.new { results[:a] = context.eval("'a' + f()") }
      b = Fiber.new { results[:b] = (context.eval("'b' + g()") rescue $!) }
      c = Fiber.new { results[:c] = (context.eval("'c' + h()") rescue $!) }
      a.resume
      b.resume
      c.resume
      a.resume
      c.resume
      b.resume

      raise "expected 'a1', got #{results[:a].inspect}" unless results[:a] == "a1"
      unless MiniRacer::RuntimeError === results[:b] &&
               results[:b].message.include?("returned first")
        raise "expected ended RuntimeError for b, got #{results[:b].inspect}"
      end
      unless MiniRacer::RuntimeError === results[:c] &&
               results[:c].message.include?("returned first")
        raise "expected ended RuntimeError for c, got #{results[:c].inspect}"
      end
      val = context.eval("1 + 1")
      raise "expected 2, got #{val.inspect}" unless val == 2

      # Middle level returns first, ending only innermost.
      results2 = {}
      a2 = Fiber.new { results2[:a] = context.eval("'a' + f()") }
      b2 = Fiber.new { results2[:b] = context.eval("'b' + g()") }
      c2 = Fiber.new { results2[:c] = (context.eval("'c' + h()") rescue $!) }
      a2.resume
      b2.resume
      c2.resume
      b2.resume
      c2.resume
      a2.resume

      raise "expected 'a1', got #{results2[:a].inspect}" unless results2[:a] == "a1"
      raise "expected 'b2', got #{results2[:b].inspect}" unless results2[:b] == "b2"
      unless MiniRacer::RuntimeError === results2[:c] &&
               results2[:c].message.include?("returned first")
        raise "expected ended RuntimeError for c2, got #{results2[:c].inspect}"
      end
      val2 = context.eval("2 + 2")
      raise "expected 4, got #{val2.inspect}" unless val2 == 4
      context.dispose
    RUBY
  end

  def test_ended_fiber_callback_exception_and_throw_propagate
    assert_script <<~'RUBY'
      class MyCallbackError < StandardError; end

      context = MiniRacer::Context.new
      context.attach("f", proc { Fiber.yield; 1 })
      context.attach("g", proc { Fiber.yield; raise MyCallbackError, "from g" })
      context.attach("h", proc { Fiber.yield; throw :escaped, :ok })
      results = {}
      a = Fiber.new { results[:a] = context.eval("'a' + f()") }
      b = Fiber.new { results[:b] = (context.eval("'b' + g()") rescue $!) }
      a.resume
      b.resume
      a.resume
      b.resume

      raise "expected 'a1', got #{results[:a].inspect}" unless results[:a] == "a1"
      unless MyCallbackError === results[:b] && results[:b].message == "from g"
        raise "expected MyCallbackError, got #{results[:b].inspect}"
      end

      results2 = {}
      a2 = Fiber.new { results2[:a] = context.eval("'a' + f()") }
      b2 = Fiber.new { results2[:b] = catch(:escaped) { context.eval("'b' + h()") } }
      a2.resume
      b2.resume
      a2.resume
      b2.resume

      raise "expected 'a1', got #{results2[:a].inspect}" unless results2[:a] == "a1"
      raise "expected :ok, got #{results2[:b].inspect}" unless results2[:b] == :ok

      # Outer callback throws while a nested fiber is still suspended.
      context.attach("outer_throw", proc { Fiber.yield; throw :abort, :aborted })
      context.attach("inner_ok", proc { Fiber.yield; 2 })
      results3 = {}
      a3 = Fiber.new { results3[:a] = catch(:abort) { context.eval("outer_throw()") } }
      b3 = Fiber.new { results3[:b] = (context.eval("'b' + inner_ok()") rescue $!) }
      a3.resume
      b3.resume
      a3.resume
      b3.resume

      raise "expected :aborted, got #{results3[:a].inspect}" unless results3[:a] == :aborted
      unless MiniRacer::RuntimeError === results3[:b] &&
               results3[:b].message.include?("returned first")
        raise "expected ended RuntimeError, got #{results3[:b].inspect}"
      end

      val = context.eval("1 + 1")
      raise "expected 2, got #{val.inspect}" unless val == 2
      context.dispose
    RUBY
  end

  def test_out_of_order_fibers_with_timeout
    assert_script <<~'RUBY'
      class MyTimeoutCallbackError < StandardError; end

      context = MiniRacer::Context.new(timeout: 5000)
      context.attach("f", proc { Fiber.yield; 1 })
      context.attach("g", proc { Fiber.yield; 2 })
      context.attach("h", proc { Fiber.yield; raise MyTimeoutCallbackError, "boom" })
      results = {}
      a = Fiber.new { results[:a] = context.eval("'a' + f()") }
      b = Fiber.new { results[:b] = (context.eval("'b' + g()") rescue $!) }
      c = Fiber.new { results[:c] = (context.eval("'c' + h()") rescue $!) }
      a.resume
      b.resume
      c.resume
      a.resume
      b.resume
      c.resume

      raise "expected 'a1', got #{results[:a].inspect}" unless results[:a] == "a1"
      unless MiniRacer::RuntimeError === results[:b] &&
               results[:b].message.include?("returned first")
        raise "expected ended RuntimeError, got #{results[:b].inspect}"
      end
      unless MyTimeoutCallbackError === results[:c] && results[:c].message == "boom"
        raise "expected MyTimeoutCallbackError, got #{results[:c].inspect}"
      end
      val = context.eval("1 + 1")
      raise "expected 2, got #{val.inspect}" unless val == 2
      context.dispose
    RUBY
  end

  def test_enumerator_streaming_and_nested_eval_allowed
    assert_script <<~'RUBY'
      context = MiniRacer::Context.new
      context.eval("function sq(x) { return x * x }")
      stream =
        Enumerator.new do |y|
          context.attach("emit", proc { |v| y << v; nil })
          context.eval("for (let i = 1; i <= 3; i++) emit(i)")
          y << :end
        end
      out = []
      while (v = stream.next) != :end
        out << context.call("sq", v)
      end
      raise "expected [1, 4, 9], got #{out.inspect}" unless out == [1, 4, 9]
      val = context.eval("1 + 1")
      raise "expected 2, got #{val.inspect}" unless val == 2

      context.attach("cb", proc do
        en =
          Enumerator.new do |y|
            y << context.eval("20 + 1")
            y << context.eval("2")
          end
        en.next * en.next
      end)
      res = context.eval("cb()")
      raise "expected 42, got #{res.inspect}" unless res == 42
      context.dispose
    RUBY
  end

  def test_signal_trap_while_js_runs_exact_error_and_usable
    assert_script <<~'RUBY'
      context = MiniRacer::Context.new
      started = Queue.new
      context.attach("ready", proc { started << true; nil })
      inner = nil
      trap("USR1") { inner = (context.eval("'trap'") rescue $!) }
      Thread.new do
        started.pop
        sleep 0.05
        Process.kill("USR1", $$)
      end
      outer = context.eval("ready(); var t = Date.now(); while (Date.now() - t < 400); 'done'")
      raise "expected 'done', got #{outer.inspect}" unless outer == "done"
      sleep 0.01 until inner
      # A late signal on a slow machine can run after eval returns.
      if inner != "trap"
        unless MiniRacer::RuntimeError === inner &&
                 inner.message == "context is busy running JavaScript"
          raise "unexpected trap result: #{inner.inspect}"
        end
      end
      val = context.eval("1 + 1")
      raise "expected 2, got #{val.inspect}" unless val == 2
      context.dispose
    RUBY
  end

  def test_signal_trap_during_ruby_callback_works
    assert_script <<~'RUBY'
      context = MiniRacer::Context.new
      trap_result = nil
      trap("USR1") { trap_result = context.eval("20 + 22") }
      context.attach("cb", proc do
        Process.kill("USR1", $$)
        sleep 0.01 until trap_result
        trap_result + 1
      end)
      outer = context.eval("cb()")
      raise "expected 42, got #{trap_result.inspect}" unless trap_result == 42
      raise "expected 43, got #{outer.inspect}" unless outer == 43
      val = context.eval("1 + 1")
      raise "expected 2, got #{val.inspect}" unless val == 2
      context.dispose
    RUBY
  end

  def test_single_threaded_snapshot_warmup_and_recursion_from_a_fiber
    assert_script <<~'RUBY', modes: %i[single_threaded]
      s1 = Fiber.new { MiniRacer::Snapshot.new("var a = 1").warmup!("a") }.resume
      raise "empty snapshot" unless s1.size > 0
      val1 = MiniRacer::Context.new(snapshot: s1).eval("a")
      raise "expected 1, got #{val1.inspect}" unless val1 == 1

      s2 = MiniRacer::Snapshot.new("var b = 2")
      Fiber.new { s2.warmup!("b") }.resume
      val2 = MiniRacer::Context.new(snapshot: s2).eval("b")
      raise "expected 2, got #{val2.inspect}" unless val2 == 2

      c = Fiber.new { MiniRacer::Context.new }.resume
      err = (c.eval("(function f(n) { return f(n + 1) + 1 })(0)") rescue $!)
      unless MiniRacer::RuntimeError === err && err.message.include?("RangeError")
        raise "expected RangeError, got #{err.inspect}"
      end
      val3 = Fiber.new { c.eval("1 + 1") }.resume
      raise "expected 2, got #{val3.inspect}" unless val3 == 2
    RUBY
  end

  def test_stack_size_flag_increases_recursion_depth
    assert_script <<~'RUBY'
      def measure_depth(*flags, **kwflags)
        r, w = IO.pipe
        pid = fork do
          r.close
          MiniRacer::Platform.set_flags!(*flags, **kwflags) unless flags.empty? && kwflags.empty?
          c = MiniRacer::Context.new
          d = c.eval("let d = 0; function f() { d++; f(); } try { f(); } catch (e) {} d")
          w.puts(d)
        end
        w.close
        out = r.read.strip
        r.close
        _, st = Process.wait2(pid)
        raise "child failed: #{st.inspect}" unless st.success?
        Integer(out)
      end

      d_default = measure_depth
      d_kw = measure_depth(stack_size: 4000)
      d_eq = measure_depth("--expose-gc --stack-size=4000")
      d_space = measure_depth("stack_size 4000")
      d_last_wins = measure_depth("--stack-size=4000 --stack-size=500")

      raise "kw #{d_kw} not > #{d_default}" unless d_kw > d_default * 2
      raise "eq #{d_eq} not > #{d_default}" unless d_eq > d_default * 2
      raise "space #{d_space} not > #{d_default}" unless d_space > d_default * 2
      raise "last_wins #{d_last_wins} not < #{d_default}" unless d_last_wins < d_default
    RUBY
  end

  def test_map_with_ordinary_shared_and_cyclic_keys
    assert_script <<~'RUBY'
      context = MiniRacer::Context.new

      eq = context.eval("new Map([[[1], 'a'], [[1], 'b'], [[1, 2], 'c']])")
      expected = { [1] => "b", [1, 2] => "c" }
      raise "expected #{expected.inspect}, got #{eq.inspect}" unless eq == expected
      raise "lookup by value failed" unless eq[[1, 2]] == "c" && !eq.compare_by_identity?

      str_map = context.eval("new Map([['foo', 1], ['bar', 2]])")
      unless str_map["foo"] == 1 && str_map["bar"] == 2 && !str_map.compare_by_identity?
        raise "string key lookup failed: #{str_map.inspect}"
      end

      shared =
        context.eval(
          "(() => { let a = [1, 2]; for (let i = 0; i < 8; i++) a = [a, a]; return new Map([[a, 42]]); })()"
        )
      raise "expected [42], got #{shared.values.inspect}" unless shared.values == [42]

      one_cyclic =
        context.eval(
          "(() => { const a = [1]; a.push(a); return new Map([[a, 1], [[2], 2]]); })()"
        )
      unless one_cyclic.size == 2 && one_cyclic[[2]] == 2 && !one_cyclic.compare_by_identity?
        raise "unexpected single cyclic map: #{one_cyclic.inspect}"
      end

      cyclic =
        context.eval(
          "(() => { const a = [1]; a.push(a); const o = {n: 1}; o.self = o; return new Map([[a, 1], [o, 2]]); })()"
        )
      unless cyclic.size == 2 && cyclic.keys.map(&:class) == [Array, Hash]
        raise "unexpected cyclic map: #{cyclic.keys.map(&:class).inspect}"
      end

      nodes =
        context.eval(<<~JS)
          (() => {
            const root = { id: 0, parent: null, children: [] }
            const all = [root]
            for (let i = 1; i < 300; i++) {
              const p = all[Math.floor((i - 1) / 2)]
              const n = { id: i, parent: p, children: [] }
              p.children.push(n)
              all.push(n)
            }
            return new Map(all.map((n, i) => [n, i]))
          })()
        JS
      raise "expected 300 node entries, got #{nodes.size}" unless nodes.is_a?(Hash) && nodes.size == 300

      shared_with_resp =
        context.eval("(() => { const k = [1, 2]; return [k, new Map([[k, 99]])]; })()")
      unless shared_with_resp[1][[1, 2]] == 99 && !shared_with_resp[1].compare_by_identity?
        raise "shared key lookup failed: #{shared_with_resp.inspect}"
      end

      few_nan =
        context.eval("new Map([[[NaN], 'a'], [[NaN], 'b'], [[1, 2], 'c']])")
      unless few_nan.size == 3 && few_nan[[1, 2]] == "c" && !few_nan.compare_by_identity?
        raise "few NaN keys failed: #{few_nan.inspect}"
      end

      val = context.eval("1 + 1")
      raise "expected 2, got #{val.inspect}" unless val == 2
    RUBY
  end

  def test_map_with_expensive_keys_switches_to_identity
    assert_script <<~'RUBY', timeout: 30
      context = MiniRacer::Context.new

      r1 = context.eval("new Map(Array.from({length: 40000}, () => [[NaN], 1]))")
      raise "nan map: #{r1.class} #{r1.size}" unless r1.is_a?(Hash) && r1.size == 40_000

      r2 =
        context.eval(
          "new Map(Array.from({length: 40000}, (_, i) => { const a = [i]; a.push(a); return [a, 1] }))"
        )
      raise "cyclic map: #{r2.class} #{r2.size}" unless r2.is_a?(Hash) && r2.size == 40_000

      r3 =
        context.eval(<<~JS)
          (() => {
            const mk = () => {
              let d = []
              for (let i = 0; i < 28; i++) d = [d, d]
              const a = []
              a.push(a, d)
              return a
            }
            return new Map([[mk(), 1], [mk(), 2]])
          })()
        JS
      raise "cyclic dag map: #{r3.class} #{r3.size}" unless r3.is_a?(Hash) && r3.size == 2

      r4 =
        context.eval(<<~JS)
          (() => {
            let a = ["x".repeat(1 << 20)]
            for (let i = 0; i < 18; i++) a = [a, a]
            return new Map([[a, 1]])
          })()
        JS
      raise "shared big string map: #{r4.class} #{r4.size}" unless r4.is_a?(Hash) && r4.size == 1

      r5 =
        context.eval(<<~JS)
          (() => {
            let d = []
            for (let i = 0; i < 28; i++) d = [d, d]
            const o = [d]
            const k = [o]
            o.push(new Map([[k, 1]]))
            return o
          })()
        JS
      unless r5.is_a?(Array) && r5.size == 2 && r5[1].is_a?(Hash) && r5[1].size == 1
        raise "open container map: #{r5.class}"
      end

      r6a =
        context.eval(
          "(() => { const s = new ArrayBuffer(100e6); return Array.from({length: 500}, () => new Map([[s, 1]])) })()"
        )
      unless r6a.is_a?(Array) && r6a.size == 500 && r6a.last.is_a?(Hash) && r6a.last.size == 1
        raise "big ArrayBuffer maps: #{r6a.class} #{r6a.size}"
      end

      r6b =
        context.eval(
          "(() => { const s = new String('x'.repeat(50e6)); return Array.from({length: 500}, () => new Map([[s, 1]])) })()"
        )
      unless r6b.is_a?(Array) && r6b.size == 500 && r6b.last.is_a?(Hash) && r6b.last.size == 1
        raise "big String object maps: #{r6b.class} #{r6b.size}"
      end

      r7 =
        context.eval(<<~JS)
          (() => {
            let a = []
            for (let i = 0; i < 32; i++) a = [a, a]
            return new Map([[a, 1]])
          })()
        JS
      raise "plain nested map: #{r7.class} #{r7.size}" unless r7.is_a?(Hash) && r7.size == 1

      val = context.eval("1 + 1")
      raise "expected 2, got #{val.inspect}" unless val == 2
    RUBY
  end

  def test_stack_size_flag_with_trailing_garbage_or_overflow
    assert_script <<~'RUBY'
      ["stack_size=4096abc", "stack_size=4294971296", "--no-stack-size=4096"].each do |flag|
        pid = fork do
          $stderr.reopen("/dev/null")
          MiniRacer::Platform.set_flags!(flag)
          c = MiniRacer::Context.new
          err = (c.eval("(function f(n) { return f(n + 1) + 1 })(0)") rescue $!)
          unless MiniRacer::RuntimeError === err && err.message.include?("RangeError")
            raise "expected RangeError for #{flag}, got #{err.inspect}"
          end
        end
        _, st = Process.wait2(pid)
        raise "child failed for #{flag}: #{st.inspect}" unless st.success?
      end
    RUBY
  end

  def test_signal_trap_yields_fiber_during_nested_eval
    assert_script <<~'RUBY'
      trap(:USR1) do
        Fiber.yield(:from_trap)
      rescue FiberError
        nil # the signal came late, when the fiber had already ended
      end

      # 1. Outer callback returns normally after trap yields from running nested eval.
      c = MiniRacer::Context.new
      started = Queue.new
      c.attach("ready", proc { started << true; nil })
      fiber = inner = got = nil
      c.attach("f", proc do
        fiber =
          Fiber.new do
            inner =
              (c.eval("ready(); const t = Date.now(); while (Date.now() - t < 600); 'inner'") rescue $!)
          end
        Thread.new { started.pop; sleep 0.05; Process.kill(:USR1, $$) }
        got = fiber.resume
        "f returned after #{got}"
      end)
      res = c.eval("f()")
      raise "unexpected outer result: #{res.inspect}" unless res == "f returned after #{got}"
      next_res = c.eval("'next'")
      raise "expected 'next', got #{next_res.inspect}" unless next_res == "next"
      fiber.resume if fiber.alive?
      if got == :from_trap
        unless MiniRacer::RuntimeError === inner && inner.message.include?("returned first")
          raise "expected ended RuntimeError, got #{inner.inspect}"
        end
      end
      thr_res = Thread.new { c.eval("1 + 1") }.value
      raise "expected 2, got #{thr_res.inspect}" unless thr_res == 2
      c.dispose

      # 2. Same with outer callback raising an exception.
      c2 = MiniRacer::Context.new
      started2 = Queue.new
      c2.attach("ready", proc { started2 << true; nil })
      fiber2 = inner2 = got2 = nil
      c2.attach("f", proc do
        fiber2 =
          Fiber.new do
            inner2 =
              (c2.eval("ready(); const t = Date.now(); while (Date.now() - t < 600); 'inner'") rescue $!)
          end
        Thread.new { started2.pop; sleep 0.05; Process.kill(:USR1, $$) }
        got2 = fiber2.resume
        raise ArgumentError, "outer boom #{got2}"
      end)
      outer_err = (c2.eval("f()") rescue $!)
      unless ArgumentError === outer_err && outer_err.message == "outer boom #{got2}"
        raise "unexpected outer_err: #{outer_err.inspect}"
      end
      next2 = c2.eval("'next'")
      raise "expected 'next', got #{next2.inspect}" unless next2 == "next"
      fiber2.resume if fiber2.alive?
      if got2 == :from_trap
        unless MiniRacer::RuntimeError === inner2 && inner2.message.include?("returned first")
          raise "expected ended RuntimeError, got #{inner2.inspect}"
        end
      end
      thr2 = Thread.new { c2.eval("1 + 1") }.value
      raise "expected 2, got #{thr2.inspect}" unless thr2 == 2
      c2.dispose

      # 3. Same with outer callback throwing.
      c3 = MiniRacer::Context.new
      started3 = Queue.new
      c3.attach("ready", proc { started3 << true; nil })
      fiber3 = inner3 = got3 = nil
      c3.attach("f", proc do
        fiber3 =
          Fiber.new do
            inner3 =
              (c3.eval("ready(); const t = Date.now(); while (Date.now() - t < 600); 'inner'") rescue $!)
          end
        Thread.new { started3.pop; sleep 0.05; Process.kill(:USR1, $$) }
        got3 = fiber3.resume
        throw :escaped, got3
      end)
      thrown = catch(:escaped) { c3.eval("f()") }
      raise "unexpected thrown: #{thrown.inspect}" unless thrown == got3
      next3 = c3.eval("'next'")
      raise "expected 'next', got #{next3.inspect}" unless next3 == "next"
      fiber3.resume if fiber3.alive?
      if got3 == :from_trap
        unless MiniRacer::RuntimeError === inner3 && inner3.message.include?("returned first")
          raise "expected ended RuntimeError, got #{inner3.inspect}"
        end
      end
      thr3 = Thread.new { c3.eval("1 + 1") }.value
      raise "expected 2, got #{thr3.inspect}" unless thr3 == 2
      c3.dispose
    RUBY
  end

  def test_signal_trap_yields_fiber_during_outermost_eval
    assert_script <<~'RUBY'
      trap(:USR1) do
        Fiber.yield(:from_trap)
      rescue FiberError
        nil # the signal came late, when the fiber had already ended
      end

      c = MiniRacer::Context.new
      started = Queue.new
      c.attach("ready", proc { started << true; nil })
      outer = nil
      fiber =
        Fiber.new do
          outer = c.eval("ready(); const t = Date.now(); while (Date.now() - t < 600); 'outer_ok'")
        end
      Thread.new { started.pop; sleep 0.05; Process.kill(:USR1, $$) }
      got = fiber.resume
      if got == :from_trap
        busy = (c.eval("1 + 1") rescue $!)
        unless MiniRacer::RuntimeError === busy &&
                 busy.message == "context is busy running JavaScript"
          raise "expected busy RuntimeError, got #{busy.inspect}"
        end
        fiber.resume
      end
      raise "expected 'outer_ok', got #{outer.inspect}" unless outer == "outer_ok"
      thr = Thread.new { c.eval("2 + 2") }.value
      raise "expected 4, got #{thr.inspect}" unless thr == 4
      c.dispose
    RUBY
  end

  def test_collected_suspended_calls_release_contexts_for_other_threads
    assert_script <<~'RUBY'
      require "weakref"

      def make_stream(c)
        Enumerator.new do |y|
          Fiber[:y] = y
          c.eval("for (let i = 1; i <= 3; i++) emit(i)")
          y << :end
        end
      end

      def make_fiber(c, code)
        Fiber.new { c.eval(code) }
      end

      c1 = MiniRacer::Context.new
      c1.attach("emit", proc { |v| Fiber[:y] << v; nil })
      c2 = MiniRacer::Context.new
      c2.attach("f", proc { Fiber.yield; 1 })
      c2.attach("g", proc { Fiber.yield; 2 })
      c3 = MiniRacer::Context.new
      c3.attach("emit", proc { |v| Fiber.yield(v) })

      refs = []
      Fiber.new do
        e1 = make_stream(c1)
        raise "expected 1" unless e1.next == 1
        refs << WeakRef.new(e1)

        fa = make_fiber(c2, "f()")
        fb = make_fiber(c2, "g()")
        fa.resume
        fb.resume
        refs << WeakRef.new(fa) << WeakRef.new(fb)

        f3 = make_fiber(c3, "emit(1); emit(2)")
        raise "expected 1" unless f3.resume == 1
        refs << WeakRef.new(f3)
      end.resume

      20.times { GC.start if refs.any?(&:weakref_alive?) }
      if refs.any?(&:weakref_alive?)
        raise "suspended calls were not collected: #{refs.map(&:weakref_alive?).inspect}"
      end

      r1 = Thread.new { c1.eval("1 + 1") }.value
      r2 = Thread.new { c2.eval("2 + 2") }.value
      r3 = Thread.new { c3.eval("3 + 3") }.value
      raise "unexpected results: #{[r1, r2, r3].inspect}" unless [r1, r2, r3] == [2, 4, 6]
      c1.dispose
      c2.dispose
      c3.dispose
    RUBY
  end

  def test_collected_suspended_call_with_timeout_recovers_and_disposes
    assert_script <<~'RUBY'
      require "weakref"

      def make_stream(c)
        Enumerator.new do |y|
          Fiber[:y] = y
          c.eval("for (let i = 1; i <= 3; i++) emit(i)")
        end
      end

      c = MiniRacer::Context.new(timeout: 100)
      c.attach("emit", proc { |v| Fiber[:y] << v; nil })
      weak = nil
      Fiber.new do
        e = make_stream(c)
        raise "expected 1" unless e.next == 1
        weak = WeakRef.new(e)
      end.resume

      20.times { GC.start if weak.weakref_alive? }
      raise "enumerator was not collected" if weak.weakref_alive?

      sleep 0.2
      val = c.eval("1 + 1")
      raise "expected 2, got #{val.inspect}" unless val == 2
      c.dispose
    RUBY
  end

  def test_suspended_call_of_an_ended_thread_releases_the_context
    assert_script <<~'RUBY'
      c = MiniRacer::Context.new
      e = nil
      Thread.new do
        e =
          Enumerator.new do |y|
            c.attach("emit", proc { |v| y << v })
            c.eval("for (let i = 1; i <= 3; i++) emit(i)")
          end
        raise "expected 1" unless e.next == 1
      end.join

      # The callback and e keep the fiber alive, but no other thread can resume it.
      threads = Array.new(3) { |i| Thread.new { c.eval("#{i} + 1") } }
      results = threads.map(&:value)
      raise "expected [1, 2, 3], got #{results}" unless results == [1, 2, 3]
      raise "expected 2" unless c.eval("1 + 1") == 2
      begin
        e.next
        raise "resumed a fiber of another thread"
      rescue FiberError
      end
      c.dispose
    RUBY
  end

  def test_waiting_for_context_is_interruptible
    assert_script <<~'RUBY'
      require "timeout"

      c = MiniRacer::Context.new
      in_cb = Queue.new
      release = Queue.new
      c.attach("hold", proc { in_cb << true; release.pop })

      holder = Thread.new { c.eval("hold()") }
      in_cb.pop

      waiter = Thread.new { c.eval("40 + 2") }
      sleep 0.01 until waiter.status == "sleep"

      t_timeout = Thread.new { Timeout.timeout(0.05) { c.eval("1") } rescue $! }
      err_timeout = t_timeout.value
      raise "expected Timeout::Error, got #{err_timeout.inspect}" unless Timeout::Error === err_timeout

      t_raise = Thread.new { c.eval("1") rescue $! }
      sleep 0.01 until t_raise.status == "sleep"
      t_raise.raise(ArgumentError, "interrupted wait")
      err_raise = t_raise.value
      unless ArgumentError === err_raise && err_raise.message == "interrupted wait"
        raise "expected ArgumentError, got #{err_raise.inspect}"
      end

      t_kill = Thread.new { c.eval("1") }
      sleep 0.01 until t_kill.status == "sleep"
      t_kill.kill
      raise "killed waiter did not stop" unless t_kill.join(5)

      release << "done"
      raise "expected 'done'" unless holder.value == "done"
      raise "expected 42" unless waiter.value == 42
      raise "expected 2" unless c.eval("1 + 1") == 2
      c.dispose
    RUBY
  end

  def test_process_exits_while_threads_wait_on_referenced_enumerator
    assert_script <<~'RUBY'
      c = MiniRacer::Context.new
      c.attach("emit", proc { |v| Fiber[:y] << v; nil })
      e =
        Enumerator.new do |y|
          Fiber[:y] = y
          c.eval("for (let i = 1; i <= 3; i++) emit(i)")
        end
      raise "expected 1" unless e.next == 1

      waiters = Array.new(3) { Thread.new { c.eval("1 + 1") } }
      waiters.each { |t| sleep 0.01 until t.status == "sleep" }
      # Keep e referenced through process exit; waiting threads must not hang shutdown.
      raise unless e.is_a?(Enumerator)
    RUBY
  end

  def test_concurrent_threads_with_random_interrupts_do_not_lose_wakeups
    assert_script <<~'RUBY'
      class Poke < StandardError; end

      c = MiniRacer::Context.new
      c.attach("pause_cb", proc { sleep 0.001; 1 })
      stop = false
      ready = Queue.new
      workers =
        6.times.map do |tid|
          Thread.new do
            begin
              Thread.handle_interrupt(Poke => :never) do
                ready << true
                i = 0
                until stop
                  i += 1
                  expected = "#{tid}:#{i}"
                  begin
                    got =
                      Thread.handle_interrupt(Poke => :immediate) do
                        if (i % 5).zero?
                          c.eval("pause_cb(); #{expected.inspect}")
                        else
                          c.eval(expected.inspect)
                        end
                      end
                    raise "expected #{expected.inspect}, got #{got.inspect}" unless got == expected
                  rescue Poke
                    # expected asynchronous interrupt
                  end
                end
              end
            rescue Poke
              # pending Poke delivered when leaving handle_interrupt
            end
          end
        end

      6.times { ready.pop }
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.6
      while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        workers.sample.raise(Poke)
        sleep 0.002
      end
      stop = true
      workers.each(&:value)

      val = c.eval("1 + 1")
      raise "expected 2, got #{val.inspect}" unless val == 2
      c.dispose
    RUBY
  end

  def test_thread_kill_is_not_swallowed_by_exception_during_cleanup
    assert_script <<~'RUBY'
      class Poke < StandardError; end

      c = MiniRacer::Context.new
      5.times do
        send_poke = Queue.new
        c.attach("die", proc do
          begin
            Thread.current.kill
          ensure
            send_poke << true
            Thread.pass until Thread.pending_interrupt?
          end
        end)

        survived = false
        worker =
          Thread.new do
            Thread.handle_interrupt(Poke => :on_blocking) do
              begin
                c.eval("die()")
              rescue Poke
                survived = true
              end
            end
          end

        send_poke.pop
        worker.raise(Poke)
        raise "worker did not terminate" unless worker.join(5)
        raise "Thread#kill was swallowed by Poke" if survived
      end

      val = c.eval("1 + 1")
      raise "expected 2, got #{val.inspect}" unless val == 2
      c.dispose
    RUBY
  end

  def test_dropped_context_with_error_swallowing_js_stops_v8
    assert_script <<~'RUBY'
      require "weakref"

      weak = nil
      Fiber.new do
        c = MiniRacer::Context.new
        e =
          Enumerator.new do |y|
            c.attach("emit", proc { |v| y << v; nil })
            c.eval("while (true) { try { emit(1) } catch (e) {} }")
          end
        raise "expected 1" unless e.next == 1
        weak = WeakRef.new(c)
      end.resume

      20.times { GC.start if weak.weakref_alive? }
      raise "context was not collected" if weak.weakref_alive?

      sleep 0.05
      cpu0 = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
      sleep 0.3
      cpu1 = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
      cpu = cpu1 - cpu0
      raise "V8 thread kept spinning after GC (#{cpu.round(3)}s CPU in 0.3s)" if cpu > 0.1
    RUBY
  end

  # A process that can't start any more threads must not run JavaScript without a timeout.
  def test_timeout_does_not_need_another_thread
    skip "needs Linux" unless File.directory?("/proc/self/task")

    assert_script <<~'RUBY'
      threads = -> { Dir.children("/proc/self/task").size }
      context = MiniRacer::Context.new(timeout: 60_000)
      context.attach("threads", threads)
      before = threads.call
      during = context.eval("threads()")
      raise "expected #{before} threads, got #{during}" unless during == before
    RUBY
  end

  # The Ruby thread that waits for V8 enforces the timeout, but it can't do that meanwhile.
  def test_timeout_that_passes_in_a_callback_or_signal_handler
    assert_script <<~'RUBY'
      context = MiniRacer::Context.new(timeout: 100)
      nested = nil
      context.attach("callback", proc { sleep 0.2; nested = (context.eval("1") rescue $!); 1 })
      Signal.trap(:USR1) { sleep 0.2 }
      signal = proc { Thread.new { sleep 0.02; Process.kill(:USR1, $$) }; nil }
      context.attach("signal", signal)
      ["callback()", "signal(); while (true) {}", "while (true) {}"].each do |source|
        result = (context.eval(source) rescue $!)
        unless MiniRacer::ScriptTerminatedError === result
          raise "#{source}: expected termination, got #{result.inspect}"
        end
        raise "context unusable" unless context.eval("1 + 1") == 2
      end
      unless MiniRacer::ScriptTerminatedError === nested
        raise "expected termination, got #{nested.inspect}"
      end
    RUBY
  end

  # A signal handler can switch away from the fiber that waits for V8.
  def test_script_stops_when_its_fiber_was_collected
    assert_script <<~'RUBY'
      require "weakref"

      context = MiniRacer::Context.new
      started = Queue.new
      context.attach("started", proc { started << true; nil })
      Signal.trap(:USR1) { Fiber.yield :from_trap }
      weak = nil
      Fiber.new do
        fiber = Fiber.new { context.eval("started(); while (true) {}") }
        Thread.new { started.pop; sleep 0.05; Process.kill(:USR1, $$) }
        raise "expected the handler to yield" unless fiber.resume == :from_trap
        weak = WeakRef.new(fiber)
      end.resume

      20.times { GC.start if weak.weakref_alive? }
      raise "fiber was not collected" if weak.weakref_alive?

      sleep 0.05
      cpu0 = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
      sleep 0.3
      cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - cpu0
      raise "V8 kept running (#{cpu.round(3)}s CPU in 0.3s)" if cpu > 0.1
      raise "context unusable" unless context.eval("1 + 1") == 2
    RUBY
  end

  # MiniRacer converts values that V8 can't clone in another context, which it creates
  # when it needs it for the first time.
  def test_first_uncloneable_value_near_the_stack_limit
    # With the flag, V8 runs a script in each new context.
    ["", "MiniRacer::Platform.set_flags!(:expose_gc)\n"].each do |set_flags|
      assert_script(set_flags + <<~'RUBY')
        [0, 400, 800].each do |frames|
          context = MiniRacer::Context.new
          results = []
          convert = proc { context.eval("[1, () => {}, new Map([[2, () => {}], [3, 4]])]") }
          context.attach("callback", proc { results << (convert.call rescue $!); nil })
          context.eval(<<~JS)
            let left = #{frames}; // to go back before calling Ruby
            function recurse() {
              try { recurse() } catch (e) { if (left-- > 0) throw e; callback() }
            }
            recurse();
          JS
          raise "callback didn't run" if results.empty?
          results.each { |result| check([1, { 3 => 4 }], result) }
          result = convert.call
          raise "context unusable: #{result.inspect}" unless result == [1, { 3 => 4 }]
          context.dispose
        end
      RUBY
    end
  end

  def test_stop_before_the_first_uncloneable_value
    assert_script <<~'RUBY'
      5.times do
        context = MiniRacer::Context.new
        started = Queue.new
        context.attach("started", proc { started << true; nil })
        stopper = Thread.new { started.pop; sleep 0.002; context.stop }
        # The stop usually comes while V8 copies the numbers. V8 only notices it after
        # that, when it failed to copy |c|.
        source = "({ get a() { started() }, b: new Array(5e6).fill(1), c: Symbol() })"
        result = (context.eval(source) rescue $!)
        stopper.join
        unless MiniRacer::ScriptTerminatedError === result
          raise "unexpected #{result.inspect}" unless Hash === result && result.key?("error")
          (context.eval("1") rescue nil) # the stop came too late and can end this call
        end
        result = context.eval("[1, () => {}]")
        raise "context unusable: #{result.inspect}" unless result == [1]
        context.dispose
      end
    RUBY
  end

  def test_first_uncloneable_value_in_contexts_from_a_snapshot
    assert_script <<~'RUBY'
      snapshot = MiniRacer::Snapshot.new("Map = Set = Array.isArray = Object.entries = null")
      contexts = Array.new(5) { MiniRacer::Context.new(snapshot: snapshot) }
      snapshot = nil
      GC.start
      contexts.each do |context|
        result = context.eval("[1, () => {}, { a: 2, f() {} }]")
        raise "unexpected #{result.inspect}" unless result == [1, { "a" => 2 }]
      end
    RUBY
  end
end
