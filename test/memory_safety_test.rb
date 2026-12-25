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

    # Returns a suspended fiber whose thread has ended.
    def orphan_fiber(&block)
      Thread.new { Fiber.new(&block).tap(&:resume) }.value
    end

    # Runs a block that must not need to wait for anything.
    def promptly(seconds = 5, &block)
      thread = Thread.new(&block)
      thread.report_on_exception = false
      raise "did not finish in #{seconds} seconds" unless thread.join(seconds)
      thread.value
    end

    def rss_mb
      File.read("/proc/self/status")[/^VmRSS:\s*(\d+)/, 1].to_i / 1024.0
    end

    class Marker; end

    # How many there are, not counting a few that the C stack can still refer to.
    def assert_few_markers(max = 3)
      3.times { GC.start }
      count = ObjectSpace.each_object(Marker).count
      raise "#{count} objects were not freed" if count > max
    end

    def callback(result)
      marker = Marker.new
      proc { marker && result }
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

  # Ruby also frees a fiber that is suspended in MiniRacer.pause without running its
  # ensure blocks.
  def test_suspended_pauses_that_were_collected
    assert_script <<~'RUBY'
      context = MiniRacer::Context.new
      drop_suspended_pauses = proc do
        40.times do
          enum = Enumerator.new { |y| MiniRacer.pause { y << 1; raise "resumed" } }
          raise unless enum.next == 1
        end
      end
      Thread.new(&drop_suspended_pauses).join
      Fiber.new(&drop_suspended_pauses).resume
      200.times { Fiber.new { recurse(60) }.resume }
      4.times { GC.start }
      200.times { Fiber.new { recurse(60) }.resume }

      check(2, context.eval("1 + 1"))
      check(:paused, MiniRacer.pause(timeout: 5) { :paused })
      promptly do
        check(3, context.eval("1 + 2"))
        check(:paused, MiniRacer.pause(timeout: 5) { :paused })
      end
    RUBY
  end

  # The pause that was nested in the collected one still keeps other threads out.
  def test_pause_goes_on_when_the_one_around_it_ends
    assert_script <<~'RUBY'
      context = MiniRacer::Context.new
      blocked = proc do
        thread = Thread.new { context.eval("1 + 1") }
        raise "the pause has ended" if thread.join(0.1)
        thread
      end

      outer = Fiber.new { MiniRacer.pause { Fiber.yield } }
      outer.resume
      thread =
        MiniRacer.pause do
          outer.resume
          raise if outer.alive?
          blocked.call
        end
      check(2, thread.value)

      Fiber.new { Fiber.new { MiniRacer.pause { Fiber.yield } }.resume }.resume
      200.times { Fiber.new { recurse(60) }.resume }
      thread = MiniRacer.pause { 4.times { GC.start }; blocked.call }
      200.times { Fiber.new { recurse(60) }.resume }
      4.times { GC.start }
      check(2, promptly { thread.value })
    RUBY
  end

  def test_pause_of_a_thread_that_ended
    assert_script <<~'RUBY'
      context = MiniRacer::Context.new
      fibers =
        3.times.map do
          fiber = orphan_fiber { MiniRacer.pause { Fiber.yield } }
          check(2, promptly { context.eval("1 + 1") })
          fiber
        end
      fibers << orphan_fiber { MiniRacer.pause { MiniRacer.pause { Fiber.yield } } }
      check(:paused, promptly { MiniRacer.pause(timeout: 0) { :paused } })
      check(:paused, MiniRacer.pause(timeout: 0) { :paused })
      check(2, context.eval("1 + 1"))
      raise unless fibers.all?(&:alive?)
    RUBY
  end

  # Something still refers to the fibers, so the GC doesn't clean up after them.
  def test_pause_after_the_thread_of_a_suspended_callback_ended
    assert_script <<~'RUBY'
      contexts = 3.times.map { MiniRacer::Context.new }
      fibers =
        contexts.map do |context|
          context.attach("suspend", proc { Fiber.yield })
          context.attach("nested", proc { context.eval("suspend()") })
          orphan_fiber do
            context.eval("try { nested() } catch { while (true) {} }")
          end
        end
      check(:paused, promptly { MiniRacer.pause(timeout: 5) { :paused } })
      check(:paused, MiniRacer.pause(timeout: 0) { :paused })
      contexts.each { |context| check(2, promptly { context.eval("1 + 1") }) }

      # Also when the context was disposed, or used by another thread meanwhile.
      fibers += contexts.map { |context| orphan_fiber { context.eval("nested()") } }
      contexts[0].dispose
      check(2, promptly { contexts[1].eval("1 + 1") })
      check(:paused, promptly { MiniRacer.pause(timeout: 5) { :paused } })
      raise unless fibers.all?(&:alive?)
    RUBY
  end

  # All while other threads drop the fibers and contexts, and wait for the contexts too.
  def test_pauses_that_end_calls_of_ended_threads_while_the_gc_frees_them
    assert_script <<~'RUBY', timeout: 60
      stop = false
      # They sleep because a thread that is always busy keeps the GVL for 100 ms.
      others = [
        proc { GC.start },
        proc { MiniRacer.pause(timeout: 20) { nil } }
      ].map { |work| Thread.new { (work.call; sleep 0.001) until stop } }
      60.times do |i|
        context = MiniRacer::Context.new
        context.attach("suspend", proc { Fiber.yield })
        fiber = context.then { |c| orphan_fiber { c.eval("suspend()") } }
        waiter = Thread.new(context) { |c| c.eval("1 + 1") } if i % 3 == 0
        context.dispose if i % 3 == 1
        fiber = nil if i.even?
        context = nil
        MiniRacer.pause(timeout: 20) { nil }
        check(2, waiter.value) if waiter
      end
      stop = true
      others.each(&:value)
    RUBY
  end

  def test_fork_after_the_thread_of_a_suspended_callback_ended
    skip "fork is not available" unless Process.respond_to?(:fork)
    assert_script <<~'RUBY', modes: %i[single_threaded]
      MiniRacer.install_fork_hooks!(timeout: 5)
      context = MiniRacer::Context.new
      context.attach("suspend", proc { Fiber.yield })
      2.times do
        fiber = orphan_fiber { context.eval("suspend()") }
        pid =
          fork do
            Thread.new { sleep 5; exit!(9) }
            check(2, context.eval("1 + 1"))
            check(:paused, MiniRacer.pause(timeout: 1) { :paused })
            context.dispose
            exit!(0)
          end
        _, status = Process.wait2(pid)
        raise "child failed: #{status.inspect}" unless status.success?
        check(3, context.eval("1 + 2"))
        raise unless fiber.alive?
      end
    RUBY
  end

  def test_exceptions_while_serializing_arguments_do_not_leak
    skip "needs Linux" unless File.exist?("/proc/self/status")
    assert_script <<~'RUBY'
      class Boom
        def initialize(&block) = @block = block
        def to_time = @block.call
      end

      context = MiniRacer::Context.new
      context.eval("function f() { return 42 }")
      big = "x" * 4_000_000
      error = ArgumentError.new("boom")
      call =
        proc do |method|
          context.public_send(method, "f", big, Boom.new { raise error })
          raise "expected an exception"
        rescue ArgumentError => e
          raise "wrong exception" unless e.equal?(error)
        end
      before = nil
      110.times do |i|
        before = rss_mb if i == 10
        %i[call call_await].each(&call)
        unless catch(:done) { context.call("f", big, Boom.new { throw :done, 1 }) } == 1
          raise "expected the thrown value"
        end
      end
      growth = rss_mb - before
      raise "leaked #{growth} MB" if growth > 100
      check(42, context.call("f", 1))
    RUBY
  end

  # The 32-bit length of the response overflows, after a part of it was written.
  def test_values_over_4_gib
    unless ENV["BIG_MEMORY_TESTS"]
      skip "needs over 10 GiB, set BIG_MEMORY_TESTS=1"
    end
    assert_script <<~'RUBY', modes: %i[default], timeout: 120
      context = MiniRacer::Context.new
      context.attach("f", proc { 1 })
      context.eval("var a = new ArrayBuffer(2 ** 31), b = new ArrayBuffer(2 ** 31); 0")
      begin
        context.eval("[a, b]")
        raise "expected an error"
      rescue MiniRacer::InternalError => e
        raise unless e.message.include?("too big")
      end
      js = "try { f(a, b) } catch (e) { e instanceof RangeError && e.message }"
      raise unless context.eval(js).include?("too big")
      raise unless context.eval("f()") == 1

      # The same in a nested call. The callback handles it, and V8 gets its result.
      context.eval("function big() { return [a, b] }; 0")
      context.attach("nested", proc do |method, source|
        context.public_send(method, source)
      rescue MiniRacer::InternalError => e
        e.message.include?("too big") ? "rescued #{method}" : e.message
      end)
      [%w[eval big()], %w[call big]].each do |method, source|
        result = context.eval("[nested(#{method.dump}, #{source.dump}), 1 + 1]")
        raise "unexpected #{result.inspect}" unless result == ["rescued #{method}", 2]
      end
    RUBY
  end

  def test_dispose_frees_v8_memory_right_away
    skip "needs Linux" unless File.exist?("/proc/self/status")
    assert_script <<~'RUBY'
      dispose = {
        thread: :dispose.to_proc,
        fiber: proc { |context| Fiber.new { context.dispose }.resume },
        # doesn't have a thread for V8 yet in single-threaded mode
        unused: :dispose.to_proc
      }
      contexts =
        dispose.map do |kind, dispose_context|
          context = MiniRacer::Context.new
          before = rss_mb
          unless kind == :unused
            context.eval("var big = new Uint8Array(100_000_000).fill(1); 0")
            raise "expected V8 to use memory" if rss_mb - before < 90
          end
          dispose_context.call(context)
          growth = rss_mb - before
          raise "#{kind}: V8 still has #{growth} MB" if growth > 30
          context
        end
      contexts.each do |context|
        context.dispose
        begin
          context.eval("1")
          raise "expected an error"
        rescue MiniRacer::ContextDisposedError
        end
      end
    RUBY
  end

  def test_disposed_contexts_have_no_threads_and_callbacks
    skip "needs Linux" unless File.directory?("/proc/self/task")
    assert_script <<~'RUBY'
      threads = -> { Dir.children("/proc/self/task").size }
      snapshot = MiniRacer::Snapshot.new("var a = 1")
      MiniRacer::Context.new.dispose
      before = threads.call
      contexts =
        30.times.map do
          context = MiniRacer::Context.new(snapshot: snapshot)
          context.attach("f", callback(41))
          check(42, context.eval("a + f()"))
          context.dispose
          context
        end
      # A thread can still be listed for a moment after it ended.
      100.times { sleep 0.01 if threads.call > before }
      raise "#{threads.call - before} threads are left" if threads.call > before
      assert_few_markers
      raise unless contexts.size == 30
    RUBY
  end

  def test_dispose_while_other_threads_use_and_dispose_the_context
    assert_script <<~'RUBY', timeout: 60
      60.times do |i|
        context = MiniRacer::Context.new(timeout: i.odd? ? 1000 : 0)
        context.attach("f", proc { sleep 0.0005; 1 })
        users =
          4.times.map do |j|
            Thread.new do
              loop { context.eval(j.zero? ? "while (true) f()" : "f()") }
            rescue MiniRacer::ContextDisposedError
              :disposed
            end
          end
        killed = Thread.new { context.eval("while (true) f()") rescue nil }
        stopper = Thread.new { 5.times { context.stop rescue nil; sleep 0.0002 } }
        sleep 0.002 * rand
        killed.kill
        3.times.map { Thread.new { context.dispose } }.each { |t| promptly { t.join } }
        users.each do |user|
          result = promptly { user.value rescue $! }
          next if result == :disposed
          raise result unless MiniRacer::ScriptTerminatedError === result
        end
        [killed, stopper].each(&:join)
        MiniRacer.pause(timeout: 5) { nil }
      end
    RUBY
  end

  def test_callbacks_that_were_replaced_are_freed
    assert_script <<~'RUBY'
      context = MiniRacer::Context.new
      context.attach("f", callback("saved"))
      context.attach("o.f", callback("old"))
      context.eval("const saved = f; 0")
      1000.times { |i| context.attach("f", callback(i)) }
      200.times { |i| context.attach("o.f", callback(i)) }
      # No JavaScript ran meanwhile, and nothing asked V8 for a GC.
      assert_few_markers(50)
      check(["saved", 999, 199], context.eval("[saved(), f(), o.f()]"))

      context.eval("delete globalThis.f; delete o.f; 0")
      context.low_memory_notification
      assert_few_markers(4)
      check("saved", context.eval("saved()"))

      # The ids get used again, but not the one of the callback that JS saved.
      100.times { |i| context.attach("g#{i}", callback(i)) }
      results = context.eval("[saved(), ...Array.from({length: 100}, (_, i) => globalThis['g' + i]())]")
      raise "wrong callbacks: #{results}" unless results == ["saved", *0...100]
    RUBY
  end

  def test_callback_that_is_collected_while_it_runs
    assert_script <<~'RUBY'
      context = MiniRacer::Context.new
      collect = proc do |value|
        context.attach("f", callback(:new))
        context.low_memory_notification
        20.times { |i| context.attach("f", callback(i)) }
        3.times { GC.start }
        "#{value} #{context.eval("f()")}"
      end
      100.times do
        context.attach("f", collect)
        js = "(() => { const g = f; delete globalThis.f; globalThis.f = 0; return g })()('done')"
        raise unless context.eval(js) == "done 19"
      end
    RUBY
  end

  def test_failed_attach_does_not_keep_the_callback
    assert_script <<~'RUBY'
      context = MiniRacer::Context.new
      context.eval(<<~JS)
        Object.defineProperty(globalThis, "getter", { get() { throw new Error("no") } })
        Object.defineProperty(globalThis, "setter", { set(f) { globalThis.saved = f; throw new Error("no") } })
        globalThis.frozen = Object.freeze({}); 0
      JS
      attach = proc do |name, result|
        context.attach(name, callback(result))
        raise "expected an error"
      rescue MiniRacer::RuntimeError
      end
      200.times do |i|
        attach.call("getter.f", i)
        attach.call("setter", i)
        begin
          context.attach(:not_a_string, callback(i))
          raise "expected an error"
        rescue TypeError
        end
      end
      # JS can still have the callback after its setter failed.
      check(199, context.eval("saved()"))
      context.eval("saved = null")
      context.low_memory_notification
      assert_few_markers

      100.times { context.attach("frozen.f", callback(1)) }
      raise unless context.eval("typeof globalThis.frozen.f === 'undefined'")
      context.low_memory_notification
      assert_few_markers

      context.dispose
      100.times do
        context.attach("f", callback(1))
        raise "expected an error"
      rescue MiniRacer::ContextDisposedError
      end
      assert_few_markers
    RUBY
  end

  def test_large_callback_result_is_freed_after_the_call
    skip "needs Linux" unless File.exist?("/proc/self/status")
    assert_script <<~'RUBY'
      context = MiniRacer::Context.new
      context.attach("big", proc { "x" * 100_000_000 })
      context.eval("0")
      before = rss_mb
      check(100_000_000, context.eval("big().length"))
      context.low_memory_notification
      GC.start
      growth = rss_mb - before
      raise "still uses #{growth} MB" if growth > 50
    RUBY
  end

  # The V8 thread used to wake up again and again to look for something to collect.
  def test_idle_context_stays_asleep_after_its_gc
    skip "needs Linux" unless File.directory?("/proc/self/task")
    assert_script <<~'RUBY', modes: %i[default]
      switches = proc do
        Dir["/proc/self/task/*/status"].sum do |file|
          File.read(file)[/^voluntary_ctxt_switches:\s*(\d+)/, 1].to_i
        end
      end
      context = MiniRacer::Context.new(ensure_gc_after_idle: 1)
      used = context.heap_stats[:used_heap_size]
      context.eval("'#{"x" * 10_000_000}'; 0")
      sleep 0.3
      before = switches.call
      sleep 0.5
      count = switches.call - before
      raise "woke up #{count} times" if count > 100
      raise "expected a GC" if context.heap_stats[:used_heap_size] - used > 1_000_000
    RUBY
  end

  # Creating a callback can run V8's GC, which removes others from the same list.
  def test_callbacks_that_are_collected_while_v8_allocates
    assert_script <<~'RUBY'
      MiniRacer::Platform.set_flags!(
        :gc_global,
        :no_incremental_marking,
        :no_opt,
        max_semi_space_size: 1,
        min_semi_space_size: 1
      )
      context = MiniRacer::Context.new
      context.attach("kept", callback("kept"))
      context.eval(<<~JS)
        let last;
        // Allocates 8 bytes per unit.
        function fill(units) {
          for (; units > 500; units -= 500) last = new Array(994);
          last = new Array(units * 2);
        }
      JS
      # Uses up most of the memory that V8 can allocate before its next GC. Returns whether
      # that was too much.
      fill = proc do |units|
        context.low_memory_notification
        8.times { |i| context.attach("f", callback(i)) }
        before = context.heap_stats[:used_heap_size]
        context.call("fill", units)
        context.heap_stats[:used_heap_size] < before + units * 4
      end
      low, high = 1000, 1_000_000
      while high - low > 1
        middle = (low + high) / 2
        fill.call(middle) ? high = middle : low = middle
      end
      # So one of these runs the GC during each allocation that attach makes.
      2.times do
        200.times do |i|
          fill.call(low - i)
          context.attach("f", callback(i))
          context.attach("later#{i}", callback(-i)) # still there when |f| is freed
          check([i, -i, "kept"], context.eval("[f(), later#{i}(), kept()]"))
        end
      end
      context.low_memory_notification
      assert_few_markers(205)
      check(-199, context.eval("later199()"))
      context.dispose
    RUBY
  end

  # A fiber that waits in the conversion of its arguments must not run the callback that
  # has the same id by then.
  def test_ended_call_does_not_run_a_new_callback_with_the_same_id
    assert_script <<~'RUBY'
      class MiniRacer::JavaScriptFunction
        def self.new(...)
          Fiber.yield if $suspend
          super
        end
      end

      context = MiniRacer::Context.new
      calls = []
      context.attach("old", proc { calls << :old })
      inner = nil
      context.attach("outer", proc do
        inner = Fiber.new do
          context.eval("old(() => {})")
        rescue MiniRacer::RuntimeError => e
          e
        end
        $suspend = true
        inner.resume
        $suspend = false
        1
      end)
      raise unless context.eval("outer()") == 1
      raise unless inner.alive?

      context.eval("delete globalThis.old; 0")
      context.low_memory_notification
      20.times { |i| context.attach("new#{i}", proc { calls << i }) }
      error = inner.resume
      raise "unexpected #{error.inspect}" unless error in MiniRacer::RuntimeError
      raise "wrong callback: #{calls}" unless calls.empty?
      context.eval("new0(() => {}); 0")
      raise unless calls == [0]
    RUBY
  end

  # V8 still waits for the callback, although nothing in ruby is left of the call.
  def test_fork_after_a_suspended_callback_was_collected
    skip "fork is not available" unless Process.respond_to?(:fork)
    assert_script <<~'RUBY', modes: %i[single_threaded], timeout: 40
      MiniRacer.install_fork_hooks!(timeout: 5)
      context = MiniRacer::Context.new
      context.attach("suspend", proc { Fiber.yield })
      drop = proc do |level|
        next drop.call(level - 1) if level > 0
        Fiber.new { context.eval("suspend()") }.resume
      end
      10.times do
        drop.call(20)
        200.times { Fiber.new { recurse(60) }.resume }
        4.times { GC.start }
        pid =
          fork do
            Thread.new { sleep 5; exit!(9) }
            raise unless context.eval("1 + 1") == 2
            raise unless MiniRacer.pause(timeout: 1) { :paused } == :paused
            context.dispose
            exit!(0)
          end
        _, status = Process.wait2(pid)
        raise "child failed: #{status.inspect}" unless status.success?
        raise unless context.eval("1 + 2") == 3
      end
    RUBY
  end

  # Without a pause, the context goes together with the fiber.
  def test_contexts_with_a_suspended_callback_are_freed
    skip "needs Linux" unless File.directory?("/proc/self/task")
    assert_script <<~'RUBY'
      MiniRacer::Context.new.eval("0") # starts V8's own threads
      before = Dir.children("/proc/self/task").size
      30.times do
        context = MiniRacer::Context.new
        context.attach("suspend", proc { Fiber.yield })
        Fiber.new { context.eval("suspend()") }.resume
      end
      200.times { Fiber.new { recurse(60) }.resume }
      4.times { GC.start }
      100.times { sleep 0.01 if Dir.children("/proc/self/task").size > before + 3 }
      left = Dir.children("/proc/self/task").size - before
      raise "#{left} threads are left" if left > 3
      check(:paused, MiniRacer.pause(timeout: 5) { :paused })
    RUBY
  end

  # Thread.list forks here, so in the child it returns the threads of the parent. The
  # child must not take that to mean that its own threads have ended.
  def test_fork_while_a_pause_looks_for_ended_threads
    skip "fork is not available" unless Process.respond_to?(:fork)
    assert_script <<~'RUBY', modes: %i[single_threaded]
      class Thread
        class << self
          alias original_list list
          def list
            threads = original_list
            hook, $hook = $hook, nil
            hook&.call
            threads
          end
        end
      end

      started = Queue.new
      go = Queue.new
      busy, idle, suspended = 3.times.map { MiniRacer::Context.new }
      [busy, idle].each { |c| c.attach("wait", proc { started << 1; go.pop }) }
      suspended.attach("suspend", proc { Fiber.yield })
      idle.eval("0")
      caller = Thread.new { busy.eval("wait()") }
      started.pop

      # MiniRacer counts calls to notice new ones. The child makes a different number of
      # them each time, so that at some point the count is the same as in the parent.
      24.times do |i|
        fiber = orphan_fiber { suspended.eval("suspend()") } if i % 4 == 0
        pid = child_caller = nil
        $hook = proc do
          next if (pid = fork)
          Thread.new { sleep 5; exit!(9) }
          (3 * i).times { idle.eval("0") }
          child_caller = Thread.new { idle.eval("wait()") }
          started.pop
        end
        begin
          MiniRacer.pause(timeout: 0.01) { raise "paused during a call" }
        rescue MiniRacer::PauseTimeoutError
        end
        unless pid
          go << i
          result = child_caller.value
          raise "unexpected #{result.inspect}" unless result == i
          exit!(0)
        end
        _, status = Process.wait2(pid)
        raise "child #{i} failed: #{status.inspect}" unless status.success?
        raise if fiber && !fiber.alive?
      end
      go << 1
      raise unless caller.value == 1
      raise unless suspended.eval("1 + 1") == 2
    RUBY
  end

  def test_suspended_argument_conversions_do_not_leak
    skip "needs Linux" unless File.exist?("/proc/self/status")
    assert_script <<~'RUBY'
      class Suspended
        def to_time = Fiber.yield(1)
      end

      class Hidden
        def respond_to_missing?(*) = Fiber.yield(1)
      end

      context = MiniRacer::Context.new
      context.attach("f", proc { ["x" * 4_000_000, Suspended.new] })
      drop = proc do
        Fiber.new { context.call("f", "x" * 4_000_000, Suspended.new) }.resume
        Fiber.new { context.call("f", "x" * 4_000_000, Hidden.new) }.resume
        Fiber.new { context.eval("f()") }.resume
        GC.start
      end
      10.times(&drop)
      before = rss_mb
      60.times(&drop)
      growth = rss_mb - before
      raise "leaked #{growth} MB" if growth > 150

      # Resumed ones go on as usual.
      context.attach("size", proc { |s, time| [s.size, time.class.name] })
      fiber = Fiber.new { context.call("size", "x" * 4_000_000, Suspended.new) }
      fiber.resume
      3.times { GC.start }
      result = fiber.resume(Time.now)
      raise "unexpected #{result.inspect}" unless result == [4_000_000, "Time"]
    RUBY
  end

  # When dispose ends |wait|, V8 goes on to copy the arguments for the other callback. That
  # call has ended, so nobody uses them.
  def test_dispose_frees_the_buffers_of_unfinished_calls
    skip "needs Linux" unless File.exist?("/proc/self/status")
    assert_script <<~'RUBY'
      contexts = []
      js = "wait({ get a() { try { wait() } catch {} return 1 }, big })"
      dispose = proc do
        context = MiniRacer::Context.new
        started = Queue.new
        context.attach("wait", proc { started << 1; sleep })
        context.eval("const big = 'x'.repeat(4e6); 0")
        thread =
          Thread.new { context.eval(js) rescue nil }
        started.pop
        context.dispose
        thread.kill.join
        contexts << context
      end
      5.times(&dispose)
      GC.start
      before = rss_mb
      40.times(&dispose)
      GC.start
      growth = rss_mb - before
      raise "leaked #{growth} MB" if growth > 80
      raise unless contexts.size == 45
    RUBY
  end

  def test_dispose_can_be_retried_if_no_thread_can_start
    unless RUBY_PLATFORM.include?("linux")
      skip "RLIMIT_NPROC only limits threads on Linux"
    end
    assert_script <<~'RUBY', modes: %i[single_threaded]
      exit if Process.uid == 0 || !Process.const_defined?(:RLIMIT_NPROC) # has no limit
      context = MiniRacer::Context.new
      soft, hard = Process.getrlimit(:NPROC)
      Process.setrlimit(:NPROC, 1, hard)
      begin
        context.dispose
        raise "expected an error"
      rescue MiniRacer::RuntimeError => e
        raise unless e.message.include?("dispose")
      end
      Process.setrlimit(:NPROC, soft, hard)
      raise unless context.eval("1 + 1") == 2

      context = MiniRacer::Context.new
      Process.setrlimit(:NPROC, 1, hard)
      (context.dispose rescue nil)
      Process.setrlimit(:NPROC, soft, hard)
      before = Dir.children("/proc/self/task").size if File.directory?("/proc/self/task")
      context.dispose
      begin
        context.eval("1")
        raise "expected an error"
      rescue MiniRacer::ContextDisposedError
      end
    RUBY
  end

  # A callback can handle an error of a nested call. V8 must still get its result.
  def test_callback_result_after_a_nested_call_failed
    assert_script <<~'RUBY'
      context = MiniRacer::Context.new
      context.attach("f", proc do |source|
        context.eval(source)
      rescue MiniRacer::RuntimeError, MiniRacer::InternalError, RangeError => e
        "rescued"
      end)
      ["'x'.repeat(2 ** 29)", "new Date(NaN)", "({ get a() { throw 1 } })"].each do |js|
        2.times { check(["rescued", 2], context.eval("[f(#{js.dump}), 1 + 1]")) }
      end
      check(20_000_000, context.eval("f(\"'x'.repeat(2e7)\").length"))
    RUBY
  end

  # Ruby strings share the memory of the buffer until either one is modified.
  def test_views_of_a_large_buffer_do_not_copy_it
    skip "needs Linux" unless File.exist?("/proc/self/status")
    assert_script <<~'RUBY', modes: %i[default]
      context = MiniRacer::Context.new
      context.eval("const big = new Uint8Array(4 << 20).fill(65).buffer; 0")
      size = 4 << 20
      ["", "big, "].each do |first|
        js = "[#{first}...Array.from({length: 256}, (_, i) => new Uint8Array(big, i))]"
        context.eval(js)
        before = rss_mb
        views = context.eval(js)
        growth = rss_mb - before
        raise "the views use #{growth} MB" if growth > 50

        buffer = views.shift unless first.empty?
        views[1].setbyte(0, 66)
        views[2] << "!"
        buffer&.setbyte(5, 67)
        raise unless views[0] == "A" * size
        raise unless views[1] == "B" + "A" * (size - 2)
        raise unless views[2] == "A" * (size - 2) + "!"
        raise unless views.drop(3).each_with_index.all? { |v, i| v == "A" * (size - 3 - i) }
        raise unless buffer.nil? || buffer == "AAAAAC" + "A" * (size - 6)
      end

      # Small views don't keep the rest of a large buffer, even when multiple views
      # reference the same backing buffer.
      GC.start
      before = rss_mb
      views = 50.times.map { context.eval("new Uint8Array(big, (4 << 20) - 1000)") }
      pair_views =
        50.times.map do
          context.eval("[new Uint8Array(big, 0, 1), new Uint8Array(big, (4 << 20) - 1000)]")
        end
      GC.start
      growth = rss_mb - before
      raise "small views use #{growth} MB" if growth > 50
      raise unless views.all? { |v| v == "A" * 1000 }
      raise unless pair_views.all? { |a, b| a == "A" && b == "A" * 1000 }
    RUBY
  end

  def test_abandoned_unsent_attach_releases_callback_and_buffer
    assert_script <<~'RUBY'
      context = MiniRacer::Context.new
      # Suspend inside Thread.list while waiting on another thread's pause, then drop
      # the fiber so attach never reaches V8.
      class Thread
        class << self
          alias original_list list
          def list
            Fiber.yield(:waiting) if $yield_in_list
            original_list
          end
        end
      end

      paused = Queue.new
      release = Queue.new
      pauser = Thread.new do
        MiniRacer.pause do
          paused << 1
          release.pop
        end
      end
      paused.pop

      60.times do |i|
        fiber =
          Fiber.new do
            $yield_in_list = true
            context.attach("x" * 4096, callback(i))
          end
        raise "did not suspend" unless fiber.resume == :waiting
        $yield_in_list = false
        fiber = nil
      end
      release << 1
      pauser.join
      4.times { GC.start(full_mark: true, immediate_sweep: true) }
      # Trigger collection of freed IDs on the context.
      context.attach("probe", proc { 42 })
      check(42, context.eval("probe()"))
      assert_few_markers
    RUBY
  end

  def test_fork_while_waiting_on_busy_context_raises_fork_error
    skip "fork is not available" unless Process.respond_to?(:fork)
    assert_script <<~'RUBY'
      class Thread
        class << self
          alias original_list list
          def list
            threads = original_list
            hook, $hook = $hook, nil
            hook&.call
            threads
          end
        end
      end

      started = Queue.new
      go = Queue.new
      context = MiniRacer::Context.new
      context.attach("wait", proc { started << 1; go.pop })
      holder = Thread.new { context.eval("wait()") }
      started.pop

      pid = nil
      $hook = proc do
        pid = fork
        go << 1 if pid
      end
      begin
        res = context.eval("1 + 1")
        raise "expected ForkError in child" if pid.nil?
        raise "unexpected #{res.inspect}" unless res == 2
      rescue MiniRacer::ForkError
        exit!(0) if pid.nil?
        raise
      end
      raise unless holder.value == 1
      _, status = Process.wait2(pid)
      raise "child failed: #{status.inspect}" unless status.success?
    RUBY
  end

  # Views that end before their buffer does are copies. A small response could have so
  # many that they take up all memory.
  def test_views_that_are_too_big_together
    unless ENV["BIG_MEMORY_TESTS"]
      skip "needs over 4 GiB, set BIG_MEMORY_TESTS=1"
    end
    assert_script <<~'RUBY', modes: %i[default], timeout: 60
      context = MiniRacer::Context.new
      begin
        context.eval(<<~JS)
          const big = new ArrayBuffer(4 << 20);
          Array.from({length: 1100}, (_, i) => new Uint8Array(big, 0, (4 << 20) - 1));
        JS
        raise "expected an error"
      rescue MiniRacer::RuntimeError => e
        raise unless e.message.include?("too big")
      end
      raise unless context.eval("1 + 1") == 2
    RUBY
  end
end
