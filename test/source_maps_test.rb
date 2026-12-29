# frozen_string_literal: true

require "test_helper"
require "json"
require "open3"
require "rbconfig"
require "tempfile"
require "timeout"

class MiniRacerSourceMapsTest < Minitest::Test
  THROW = "throw new Error('bundle.js:1:7')"
  FUNCTION = "function fail() { #{THROW}; }"

  def teardown
    @context&.dispose
  end

  def test_source_maps_requires_a_boolean
    [nil, 1, "false"].each do |value|
      assert_raises(ArgumentError) do
        MiniRacer::Context.new(source_maps: value)
      end
    end
  end

  def test_truffleruby_rejects_source_maps
    skip "TruffleRuby only" unless RUBY_ENGINE == "truffleruby"

    assert_raises(MiniRacer::Error) do
      MiniRacer::Context.new(source_maps: true)
    end
  end

  def test_source_maps_are_off_by_default
    skip "V8 only" unless RUBY_ENGINE == "ruby"
    @context = MiniRacer::Context.new
    error = eval_error(mapped(THROW))
    assert_includes error.backtrace.first, "bundle.js:1:7"
  end

  def test_only_javascript_backtrace_frames_are_mapped
    skip "V8 only" unless RUBY_ENGINE == "ruby"
    @context =
      MiniRacer::Context.new(source_maps: true, capture_error_values: true)
    error = eval_error(mapped(THROW))
    assert_equal "Error: bundle.js:1:7", error.message
    assert_includes error.backtrace.first, "JavaScript at original.ts:7:3"
    assert(error.backtrace.any? { |frame| frame.include?(__FILE__) })
    assert_includes error.error_value["stack"], "at bundle.js:1:7"
  end

  def test_later_calls_use_the_map_for_their_context
    first = context
    second = MiniRacer::Context.new(source_maps: true)
    first.eval(mapped(FUNCTION, "first.ts"), filename: "bundle.js")
    second.eval(mapped(FUNCTION, "second.ts"), filename: "bundle.js")

    [first, second].zip(%w[first.ts second.ts])
      .each do |ctx, source|
        error = assert_raises(MiniRacer::RuntimeError) { ctx.call("fail") }
        assert_includes error.backtrace.first, "#{source}:7:3"
      end
  ensure
    second&.dispose
  end

  def test_contexts_share_a_map_but_only_parse_it_on_a_matching_error
    first = context
    second = MiniRacer::Context.new(source_maps: true)
    source = mapped(FUNCTION, "shared.ts")
    parses = 0
    parse = JSON.method(:parse)
    count =
      lambda do |json, **options|
        parses += 1 if json.include?("shared.ts")
        parse.call(json, **options)
      end

    JSON.stub(:parse, count) do
      first.eval(source, filename: "a.js")
      second.eval(source.dup, filename: "b.js")
      assert_raises(MiniRacer::RuntimeError) { first.eval(THROW) }
      assert_equal 0, parses

      threads =
        [first, second].map do |ctx|
          Thread.new do
            ctx.call("fail")
          rescue MiniRacer::RuntimeError => e
            e.backtrace.first
          end
        end
      threads.each { |thread| assert_includes thread.value, "shared.ts:7:3" }
      first.dispose
      GC.start
      error = assert_raises(MiniRacer::RuntimeError) { second.call("fail") }
      assert_includes error.backtrace.first, "shared.ts:7:3"
      assert_equal 1, parses
    end
  ensure
    second&.dispose
  end

  def test_disposing_the_last_context_allows_map_collection
    skip "V8 only" unless RUBY_ENGINE == "ruby"

    script = <<~'RUBY'
      require "mini_racer"

      def load_and_dispose(ctx)
        map = [JSON.generate(version: 3, sources: ["gc.ts"], mappings: "AAME")].pack("m0")
        code = "throw new Error('boom')\n//# sourceMappingURL=data:application/json;base64,#{map}"
        ctx.eval(code, filename: "bundle.js")
        abort "expected an error"
      rescue MiniRacer::RuntimeError => e
        abort "not mapped: #{e.backtrace.first}" unless e.backtrace.first.include?("gc.ts:7:3")
        ctx.dispose
      end

      ctx = MiniRacer::Context.new(source_maps: true)
      load_and_dispose(ctx)
      3.times { GC.start(full_mark: true, immediate_sweep: true) }
      map_class = ctx.class.const_get(:SourceMaps)::Map
      puts ObjectSpace.each_object(map_class).count
    RUBY

    stdout, stderr, status =
      Open3.capture3(RbConfig.ruby, "-Ilib", "-e", script)
    assert status.success?, "subprocess failed: #{stderr}"
    assert_equal "0", stdout.strip
  end

  def test_generated_columns_and_cross_line_deltas
    # On line 2, columns 1, 9 and 10 map to different positions. The call
    # on line 4 uses negative source, line and column deltas from column 10.
    code = "function f() {\n  throw new Error('oops');\n}\nf()"
    source =
      mapped(
        code,
        sourceRoot: "webpack:///src",
        sources: %w[a.ts b.ts],
        names: ["fail"],
        mappings: ";AAAA,QCEGA,CAAC;;ADDF"
      )
    error = eval_error(source)
    assert_equal "JavaScript at f (webpack:///src/b.ts:3:4)", error.backtrace[0]
    assert_equal "JavaScript at webpack:///src/a.ts:2:3", error.backtrace[1]
  end

  def test_multidigit_deltas
    # Generated column 16 starts a segment at original line 32, column 64
    # (all zero-based). The following segment subtracts both deltas.
    source = (" " * 16) + THROW
    error = eval_error(mapped(source, mappings: "gBAgCgE"))
    assert_equal "JavaScript at original.ts:33:65", error.backtrace.first
    error = eval_error(mapped(source, mappings: "gBAgCgE,CAhChE"))
    assert_equal "JavaScript at original.ts:1:1", error.backtrace.first
  end

  def test_source_root_joining_and_absolute_sources
    [
      %w[/ a.ts /a.ts:7:3],
      %w[webpack:///src/ a.ts webpack:///src/a.ts:7:3],
      %w[webpack:///src /abs/a.ts /abs/a.ts:7:3],
      %w[webpack:///src webpack-internal:///a.ts webpack-internal:///a.ts:7:3]
    ].each do |root, source_name, expected|
      error = eval_error(mapped(THROW, source_name, sourceRoot: root))
      assert_equal "JavaScript at #{expected}", error.backtrace.first
    end
  end

  def test_sparse_lookups_in_both_directions_on_a_minified_line
    code = "function a(){#{THROW}}" + (" " * 3000) + "function b(){#{THROW}}"
    # Every generated column maps to the same column in the original.
    mappings = "AAAA" + (",CAAC" * code.size)
    context.eval(mapped(code, mappings: mappings), filename: "bundle.js")
    %w[b a b].each do |name|
      column = (name == "a" ? code.index("new") : code.rindex("new")) + 1
      error = assert_raises(MiniRacer::RuntimeError) { context.call(name) }
      assert_includes error.backtrace.first, "original.ts:1:#{column}"
    end
  end

  def test_recent_cache_eviction_preserves_accuracy
    body =
      140.times.map { |i| "function f#{i}(){throw new Error('x')}" }.join("\n")
    mappings = 140.times.map { |i| i.zero? ? "AAAA" : "AACA" }.join(";")
    context.eval(mapped(body, mappings: mappings), filename: "bundle.js")

    # More distinct locations than the bounded cache, then revisit the first.
    [*0...140, 0, 139].each do |i|
      error = assert_raises(MiniRacer::RuntimeError) { context.call("f#{i}") }
      assert_equal "JavaScript at f#{i} (original.ts:#{i + 1}:1)",
                   error.backtrace.first
    end
  end

  def test_unmapped_or_invalid_segments_keep_the_generated_position
    # The error begins at zero-based column 6: a gap, an explicitly unmapped
    # segment, a truncated mapping, an overlong VLQ, negative delta, negative
    # original line, 6-field segment, and truncated optional name respectively.
    [
      "OAAA",
      "AAAA,M",
      "AA",
      "AAA",
      "g" * 100,
      "DAAA",
      "AADA",
      "AAAAAA",
      "AAAAg"
    ].each do |mappings|
      error = eval_error(mapped(THROW, mappings: mappings))
      assert_equal "JavaScript at bundle.js:1:7", error.backtrace.first
    end
  end

  def test_reusing_a_filename_without_a_map_clears_the_mapping
    ["42", "", "   \n  ", "\n;void 0;"].each do |source|
      context.eval(mapped(FUNCTION), filename: "bundle.js")
      context.eval(source, filename: "bundle.js")
      error = assert_raises(MiniRacer::RuntimeError) { context.call("fail") }
      assert_includes error.backtrace.first, "bundle.js:1:"
    end
  end

  def test_eval_await_maps_rejections
    source =
      mapped("Promise.reject(new Error('failed'))", charset: ";charset=utf-8")
    error =
      assert_raises(MiniRacer::RuntimeError) do
        context.eval_await(source, filename: "bundle.js")
      end
    assert_includes error.backtrace.first, "original.ts:7:3"
  end

  def test_case_insensitive_data_url_header
    data = [source_map("upper.ts")].pack("m0")
    source =
      "#{THROW}\n//# sourceMappingURL=DATA:APPLICATION/JSON;CHARSET=UTF-8;BASE64,#{data}"
    error = eval_error(source)
    assert_equal "JavaScript at upper.ts:7:3", error.backtrace.first
  end

  def test_async_call_and_unicode_filenames
    source =
      mapped("async function fail() { throw new Error('é'); }", "src/é.ts")
    context.eval("#{source}\r\n", filename: "dist/é.js")
    error =
      assert_raises(MiniRacer::RuntimeError) { context.call_await("fail") }
    context.dispose
    assert_equal "JavaScript at fail (src/é.ts:7:3)", error.backtrace.first
  end

  def test_non_utf8_filename_encodings_match_v8_frames
    [
      "dist/\xE9.js".dup.force_encoding(Encoding::ISO_8859_1),
      "dist/\u00e9.js".encode(Encoding::UTF_16LE),
      "b\x00\x00\xD8".b.force_encoding(Encoding::UTF_16LE), # unpaired surrogate
      "dist/é.js".b
    ].each do |filename|
      error =
        assert_raises(MiniRacer::RuntimeError) do
          context.eval(mapped(THROW, "src/é.ts"), filename: filename)
        end
      assert_equal "JavaScript at src/é.ts:7:3", error.backtrace.first
    end
  end

  def test_utf16_source_is_not_corrupted
    source = THROW.encode(Encoding::UTF_16LE)
    error =
      assert_raises(MiniRacer::RuntimeError) do
        context.eval(source, filename: "bundle.js")
      end
    assert_equal "JavaScript at bundle.js:1:7", error.backtrace.first
  end

  def test_frame_parsing_with_async_anonymous_parens_and_colons
    # Anonymous async frame ("at async bundle.js:...")
    async_code =
      "async function inner(){ await 1; throw new Error('boom') }\n" \
        "(async () => { await inner() })()"
    error =
      assert_raises(MiniRacer::RuntimeError) do
        context.eval_await(
          mapped(async_code, "async.ts", mappings: "AAME;AAEC"),
          filename: "bundle.js"
        )
      end
    assert_equal "JavaScript at inner (async.ts:7:3)", error.backtrace[0]
    assert_equal "JavaScript at async async.ts:9:4", error.backtrace[1]

    # Filenames containing spaces and parentheses (both unwrapped and wrapped)
    paren_file = "dir (1)/bundle.js"
    context.eval(mapped("42", "suffix.ts"), filename: "1)/bundle.js")
    error =
      assert_raises(MiniRacer::RuntimeError) do
        context.eval(
          mapped("#{FUNCTION}\nfail()", "p.ts", mappings: "AAME;AAEC"),
          filename: paren_file
        )
      end
    assert_equal "JavaScript at fail (p.ts:7:3)", error.backtrace[0]
    assert_equal "JavaScript at p.ts:9:4", error.backtrace[1]

    # Function name containing parentheses
    fn_paren = '({ "a (b)"() { throw new Error("x"); } })["a (b)"]()'
    error = eval_error(mapped(fn_paren, "fn.ts"))
    assert_equal "JavaScript at a (b) (fn.ts:7:3)", error.backtrace[0]

    # Filename containing colons
    error =
      assert_raises(MiniRacer::RuntimeError) do
        context.eval(
          mapped("#{FUNCTION}\nfail()", "colon.ts", mappings: "AAME;AAEC"),
          filename: "webpack:///src/a:b.js"
        )
      end
    assert_equal "JavaScript at fail (colon.ts:7:3)", error.backtrace[0]
    assert_equal "JavaScript at colon.ts:9:4", error.backtrace[1]

    # Eval inside a mapped function leaves the eval frame intact and maps caller
    eval_code = 'function outer() { eval("throw new Error(\'e\')"); } outer()'
    error = eval_error(mapped(eval_code, "outer.ts"))
    assert_includes error.backtrace[0], "eval (eval at outer ("
    assert_equal "JavaScript at outer (outer.ts:7:3)", error.backtrace[1]
  end

  def test_load_registers_the_map_without_serializing_the_completion_value
    Tempfile.create(%w[bundle .js]) do |file|
      file.write(mapped(<<~JS))
        #{FUNCTION}
        function run() { fail(); }
        ({ get value() { throw new Error('unexpected'); } })
      JS
      file.close
      assert_nil context.load(file.path)
      error = assert_raises(MiniRacer::RuntimeError) { context.call("run") }
      assert_includes error.backtrace.first, "original.ts:7:3"
      assert_includes error.backtrace[1], "#{file.path}:2:"
    end
  end

  def test_bad_inline_map_preserves_the_original_error
    deep_json = [("[" * 200) + ("]" * 200)].pack("m0")
    bad_utf8_source = [
      "{\"version\":3,\"sources\":[\"a\xFFb.ts\"],\"mappings\":\"AAME\"}".b
    ].pack("m0")
    null_source = [
      JSON.generate(version: 3, sources: [nil], names: [], mappings: "AAME")
    ].pack("m0")
    indexed_map = [JSON.generate(version: 3, sections: [])].pack("m0")

    [
      "",
      "!!!",
      "A",
      "===",
      "WA==",
      "W10=",
      deep_json,
      bad_utf8_source,
      null_source,
      indexed_map
    ].each do |payload|
      error =
        eval_error(
          "#{THROW}\n//# sourceMappingURL=data:application/json;base64,#{payload}"
        )
      assert_equal "Error: bundle.js:1:7", error.message
      assert_equal "JavaScript at bundle.js:1:7", error.backtrace.first
    end
  end

  def test_external_maps_are_ignored
    Tempfile.create(%w[bundle .map]) do |file|
      file.write(source_map("external.ts"))
      file.close
      error = eval_error("#{THROW}\n//# sourceMappingURL=#{file.path}")
      assert_includes error.backtrace.first, "bundle.js:1:7"
    end
  end

  def test_trailing_and_preceding_source_url_directives
    # //# sourceMappingURL= followed by //# sourceURL= (with filename:, without filename:, and via load)
    trailing_with_filename =
      "#{mapped(THROW, "trailing.ts")}\n//# sourceURL=virtual.js\n"
    error = eval_error(trailing_with_filename)
    assert_equal "JavaScript at trailing.ts:7:3", error.backtrace.first

    error =
      assert_raises(MiniRacer::RuntimeError) do
        context.eval(
          "#{mapped(THROW, "no_filename.ts")}\n//# sourceURL=virtual2.js"
        )
      end
    assert_equal "JavaScript at no_filename.ts:7:3", error.backtrace.first

    Tempfile.create(%w[bundle .js]) do |file|
      file.write(
        "#{mapped(FUNCTION, "loaded_trailing.ts")}\n//# sourceURL=loaded_virtual.js\n"
      )
      file.close
      assert_nil context.load(file.path)
      error = assert_raises(MiniRacer::RuntimeError) { context.call("fail") }
      assert_equal "JavaScript at fail (loaded_trailing.ts:7:3)",
                   error.backtrace.first
    end

    # //# sourceURL= placed directly above //# sourceMappingURL=
    preceding =
      "#{THROW}\n//# sourceURL=preceding.js\n//# sourceMappingURL=data:application/json;base64,#{[source_map("preceding.ts")].pack("m0")}"
    error = assert_raises(MiniRacer::RuntimeError) { context.eval(preceding) }
    assert_equal "JavaScript at preceding.ts:7:3", error.backtrace.first

    # Shift_JIS filename is transcoded to match V8's frame
    sjis_filename = "dist/日本語.js".encode(Encoding::Shift_JIS)
    error =
      assert_raises(MiniRacer::RuntimeError) do
        context.eval(mapped(THROW, "src/日本語.ts"), filename: sjis_filename)
      end
    assert_equal "JavaScript at src/日本語.ts:7:3", error.backtrace.first

    # Leading-newline sourceURL directives must not loop infinitely in prepare.
    [
      "\n//# sourceURL=virtual.js",
      "\n//# sourceURL=virtual.js\n",
      "\n//# sourceURL=one.js\n//# sourceURL=two.js"
    ].each { |script| Timeout.timeout(2) { assert_nil context.eval(script) } }

    # V8 magic-comment parser rejects missing space, extra space, trailing
    # non-whitespace, and lets an empty trailing sourceURL override earlier ones.
    [
      "#{THROW}\n//#sourceURL=ignored.js\n//# sourceMappingURL=data:application/json;base64,#{[source_map("bad_no_space.ts")].pack("m0")}",
      "#{THROW}\n//#  sourceURL=ignored.js\n//# sourceMappingURL=data:application/json;base64,#{[source_map("bad_two_spaces.ts")].pack("m0")}",
      "#{mapped(THROW, "bad_trailing.ts")}\n//# sourceURL=ignored.js trailing",
      "#{mapped(THROW, "empty_override.ts")}\n//# sourceURL=first.js\n//# sourceURL="
    ].each do |script|
      error =
        assert_raises(MiniRacer::RuntimeError) do
          context.eval(script, filename: "fallback.js")
        end
      assert_includes error.backtrace.first, ".ts:7:3"
    end
  end

  def test_concurrent_evals_and_dispose_resolve_against_their_own_source_maps
    entered = Queue.new
    release = Queue.new
    context.attach(
      "pauseHere",
      proc do
        entered << true
        release.pop
      end
    )

    first_source = mapped("pauseHere(); #{THROW}", "first.ts", mappings: "AASE")
    second_source = mapped(THROW, "second.ts")

    t1 =
      Thread.new do
        context.eval(first_source, filename: "shared.js")
      rescue MiniRacer::RuntimeError => e
        e
      end
    entered.pop

    # While t1 is paused inside a callback, t2 queues an eval for the SAME
    # filename with a different source map. t2 must not clobber t1's map.
    t2 =
      Thread.new do
        context.eval(second_source, filename: "shared.js")
      rescue MiniRacer::RuntimeError => e
        e
      end
    wait_until_sleeping(t2)
    release << true

    err1 = t1.value
    err2 = t2.value
    assert_instance_of MiniRacer::RuntimeError, err1
    assert_instance_of MiniRacer::RuntimeError, err2
    assert_includes err1.backtrace.first, "first.ts:"
    assert_equal "JavaScript at second.ts:7:3", err2.backtrace.first

    # Clearing a filename in a queued eval also must not strip an in-flight eval's map.
    t3 =
      Thread.new do
        context.eval(first_source, filename: "shared.js")
      rescue MiniRacer::RuntimeError => e
        e
      end
    entered.pop
    t4 = Thread.new { context.eval("42", filename: "shared.js") }
    wait_until_sleeping(t4)
    release << true

    err3 = t3.value
    assert_instance_of MiniRacer::RuntimeError, err3
    assert_includes err3.backtrace.first, "first.ts:"
    assert_equal 42, t4.value

    # Mutating a mutable filename string while queued must not skew map registration.
    t5 =
      Thread.new do
        context.eval(first_source, filename: "shared.js")
      rescue MiniRacer::RuntimeError => e
        e
      end
    entered.pop
    mutable_name = +"queued_first.js"
    t6 =
      Thread.new do
        context.eval(mapped(THROW, "mutable.ts"), filename: mutable_name)
      rescue MiniRacer::RuntimeError => e
        e
      end
    wait_until_sleeping(t6)
    mutable_name.replace("mutated_second.js")
    release << true
    t5.value
    err6 = t6.value
    assert_instance_of MiniRacer::RuntimeError, err6
    assert_equal "JavaScript at mutable.ts:7:3", err6.backtrace.first

    # Concurrent dispose clearing @source_maps while an error resolves against its snapshot.
    script = <<~'RUBY'
      require "json"
      require "mini_racer"

      ctx = MiniRacer::Context.new(source_maps: true)
      snap_cls = MiniRacer::Context.const_get(:SourceMaps)::Snapshot
      resolving = Queue.new
      disposed = Queue.new
      snap_cls.prepend(Module.new do
        define_method(:resolve) do |frame|
          resolving << true
          disposed.pop
          super(frame)
        end
      end)

      map = [JSON.generate(version: 3, sources: ["disposed.ts"], mappings: "AAME")].pack("m0")
      code = "throw new Error('boom')\n//# sourceMappingURL=data:application/json;base64,#{map}"
      t = Thread.new do
        ctx.eval(code, filename: "d.js")
      rescue MiniRacer::RuntimeError => e
        e
      end
      resolving.pop
      ctx.dispose
      disposed << true
      err = t.value
      abort "unexpected backtrace: #{err.backtrace.first}" unless err.backtrace.first == "JavaScript at disposed.ts:7:3"
    RUBY
    _stdout, stderr, status =
      Open3.capture3(
        RbConfig.ruby,
        "-I#{File.expand_path("../lib", __dir__)}",
        "-e",
        script
      )
    assert status.success?, "dispose snapshot race failed: #{stderr}"
  end

  def test_nested_eval_same_filename_preserves_outer_source_map
    nested_source = nil
    context.attach(
      "runNested",
      proc { context.eval(nested_source, filename: "shared.js") }
    )

    outer_source = mapped("runNested(); #{THROW}", "outer.ts", mappings: "AASE")

    # Nested eval replacing the same filename with a different map.
    nested_source = mapped("function fromNested() { #{THROW} }; 1", "nested.ts")
    error =
      assert_raises(MiniRacer::RuntimeError) do
        context.eval(outer_source, filename: "shared.js")
      end
    assert_includes error.backtrace.first, "outer.ts:"
    nested_err =
      assert_raises(MiniRacer::RuntimeError) { context.call("fromNested") }
    assert_includes nested_err.backtrace.first, "nested.ts:"

    # Nested eval deleting the same filename's map (eval without map).
    nested_source = "42"
    error =
      assert_raises(MiniRacer::RuntimeError) do
        context.eval(outer_source, filename: "shared.js")
      end
    assert_includes error.backtrace.first, "outer.ts:"
  end

  def test_released_snapshots_and_callback_errors_allow_map_collection
    skip "V8 only" unless RUBY_ENGINE == "ruby"

    script = <<~'RUBY'
      require "json"
      require "mini_racer"

      ctx = MiniRacer::Context.new(source_maps: true)
      ctx.attach("boom", proc { raise "ruby callback error" })
      map = [JSON.generate(version: 3, sources: ["cb.ts"], mappings: "AAME")].pack("m0")
      code = "boom()\n//# sourceMappingURL=data:application/json;base64,#{map}"
      begin
        ctx.eval(code, filename: "bundle.js")
        abort "expected callback error"
      rescue RuntimeError => e
        abort "wrong error: #{e}" unless e.message == "ruby callback error"
      end

      # Simulate a stale C-stack reference keeping the released Snapshot alive
      # across dispose (conservative GC).
      maps = ctx.instance_variable_get(:@source_maps)
      retained_snapshot = maps.snapshot
      maps.release_snapshot(retained_snapshot)
      ctx.dispose

      # Also simulate a snapshot leased across dispose and released afterward.
      ctx2 = MiniRacer::Context.new(source_maps: true)
      map2 = [JSON.generate(version: 3, sources: ["late.ts"], mappings: "AAME")].pack("m0")
      ctx2.eval("1\n//# sourceMappingURL=data:application/json;base64,#{map2}", filename: "late.js")
      maps2 = ctx2.instance_variable_get(:@source_maps)
      late_snapshot = maps2.snapshot
      ctx2.dispose
      resolved = late_snapshot.resolve("JavaScript at late.js:1:7")
      abort "late snapshot did not resolve: #{resolved}" unless resolved.include?("late.ts:7:3")
      maps2.release_snapshot(late_snapshot)

      3.times { GC.start(full_mark: true, immediate_sweep: true) }
      map_class = ctx.class.const_get(:SourceMaps)::Map
      count = ObjectSpace.each_object(map_class).count
      abort "expected 0 maps, got #{count}" unless count == 0
      abort "snapshot unexpectedly nil" unless retained_snapshot && late_snapshot
    RUBY

    _stdout, stderr, status =
      Open3.capture3(
        RbConfig.ruby,
        "-I#{File.expand_path("../lib", __dir__)}",
        "-e",
        script
      )
    assert status.success?, "subprocess failed: #{stderr}"
  end

  def test_source_maps_context_works_inside_signal_trap
    skip "V8 only" unless RUBY_ENGINE == "ruby"
    skip "USR1 trap not supported" unless Signal.list.key?("USR1")

    script = <<~'RUBY'
      require "json"
      require "mini_racer"

      ctx = MiniRacer::Context.new(source_maps: true)
      map = [JSON.generate(version: 3, sources: ["trap.ts"], mappings: "AAME")].pack("m0")
      ctx.eval("function f() { return 7 }\n//# sourceMappingURL=data:application/json;base64,#{map}", filename: "t.js")

      trap_error = nil
      trap_done = false
      trap(:USR1) do
        begin
          val = ctx.eval("1 + 2", filename: "other.js")
          raise "bad eval #{val}" unless val == 3
          val = ctx.call("f")
          raise "bad call #{val}" unless val == 7
          ctx.dispose
        rescue Exception => e
          trap_error = e
        ensure
          trap_done = true
        end
      end

      Process.kill(:USR1, Process.pid)
      sleep 0.01 until trap_done
      raise trap_error if trap_error
    RUBY

    _stdout, stderr, status =
      Open3.capture3(
        RbConfig.ruby,
        "-I#{File.expand_path("../lib", __dir__)}",
        "-e",
        script
      )
    assert status.success?, "trap handler failed: #{stderr}"
  end

  def test_source_maps_error_in_signal_trap_uncontended_and_contended
    skip "V8 only" unless RUBY_ENGINE == "ruby"
    skip "USR1 trap not supported" unless Signal.list.key?("USR1")

    script = <<~'RUBY'
      require "json"
      require "mini_racer"

      source_maps_cls = MiniRacer::Context.const_get(:SourceMaps)
      cache = source_maps_cls.const_get(:CACHE)
      global_lock = source_maps_cls.const_get(:LOCK)

      ctx = MiniRacer::Context.new(source_maps: true)
      map_data = [JSON.generate(version: 3, sources: ["trap.ts"], mappings: "AAME")].pack("m0")
      ctx.eval(
        "function boom() { throw new Error('trap boom') }\n//# sourceMappingURL=data:application/json;base64,#{map_data}",
        filename: "t.js"
      )

      run_in_trap = proc do |&blk|
        result = nil
        err = nil
        done = false
        trap(:USR1) do
          begin
            result = blk.call
          rescue Exception => e
            err = e
          ensure
            done = true
          end
        end
        Process.kill(:USR1, Process.pid)
        sleep 0.005 until done
        raise err if err
        result
      end

      # 1. Uncontended trap: mapped error stays MiniRacer::RuntimeError and resolves to original location.
      bt1 = run_in_trap.call do
        ctx.call("boom")
        raise "expected RuntimeError"
      rescue MiniRacer::RuntimeError => e
        e.backtrace
      end
      abort "uncontended trap did not map frame: #{bt1.inspect}" unless bt1.first.include?("trap.ts:7:3")

      # 2. Contended global LOCK in trap: stays MiniRacer::RuntimeError with unmapped fallback,
      # and registering a new mapped script in trap also stays usable.
      bt2 = nil
      bt2_new = nil
      global_lock.synchronize do
        bt2, bt2_new = run_in_trap.call do
          first_bt =
            begin
              ctx.call("boom")
              raise "expected RuntimeError"
            rescue MiniRacer::RuntimeError => e
              e.backtrace
            end
          new_map = [JSON.generate(version: 3, sources: ["new_trap.ts"], mappings: "AAME")].pack("m0")
          second_bt =
            begin
              ctx.eval(
                "throw new Error('new trap boom')\n//# sourceMappingURL=data:application/json;base64,#{new_map}",
                filename: "new_t.js"
              )
              raise "expected RuntimeError"
            rescue MiniRacer::RuntimeError => e
              e.backtrace
            end
          [first_bt, second_bt]
        end
      end
      abort "contended LOCK trap lost frame: #{bt2.inspect}" unless bt2.first.include?("t.js:1:")
      abort "contended LOCK new map failed: #{bt2_new.inspect}" unless bt2_new.first.include?("new_trap.ts:7:3")

      # 3. Contended per-Map @lock in trap: stays MiniRacer::RuntimeError with unmapped fallback.
      files = ctx.instance_variable_get(:@source_maps).instance_variable_get(:@files)
      map_obj = cache[files["t.js"]]
      map_lock = map_obj.instance_variable_get(:@lock)
      bt3 = nil
      map_lock.synchronize do
        bt3 = run_in_trap.call do
          ctx.call("boom")
          raise "expected RuntimeError"
        rescue MiniRacer::RuntimeError => e
          e.backtrace
        end
      end
      abort "contended Map @lock trap lost frame: #{bt3.inspect}" unless bt3.first.include?("t.js:1:")

      # 4. After locks are released, mapped resolution still works normally.
      begin
        ctx.call("boom")
        abort "expected RuntimeError"
      rescue MiniRacer::RuntimeError => e
        abort "post-trap mapping broken: #{e.backtrace.inspect}" unless e.backtrace.first.include?("trap.ts:7:3")
      end

      ctx.dispose
    RUBY

    _stdout, stderr, status =
      Open3.capture3(
        RbConfig.ruby,
        "-I#{File.expand_path("../lib", __dir__)}",
        "-e",
        script
      )
    assert status.success?, "trap source maps test failed: #{stderr}"
  end

  def test_source_maps_interrupted_first_parse_does_not_disable_map
    skip "V8 only" unless RUBY_ENGINE == "ruby"

    script = <<~'RUBY'
      require "json"
      require "mini_racer"

      ctx = MiniRacer::Context.new(source_maps: true)
      map_data = [JSON.generate(version: 3, sources: ["retry.ts"], mappings: "AAME")].pack("m0")
      ctx.eval(
        "function boom() { throw new Error('boom') }\n//# sourceMappingURL=data:application/json;base64,#{map_data}",
        filename: "retry.js"
      )

      # Simulate an asynchronous interrupt during the first JSON.parse.
      interrupted_once = false
      JSON.singleton_class.prepend(Module.new do
        define_method(:parse) do |*args, **kwargs|
          unless interrupted_once
            interrupted_once = true
            raise Interrupt, "simulated interrupt during first parse"
          end
          super(*args, **kwargs)
        end
      end)

      begin
        ctx.call("boom")
        abort "expected Interrupt on first parse"
      rescue Interrupt
      end

      # Map must not be permanently disabled and its lock must not be leaked.
      files = ctx.instance_variable_get(:@source_maps).instance_variable_get(:@files)
      map_obj = MiniRacer::Context.const_get(:SourceMaps).const_get(:CACHE)[files["retry.js"]]
      abort "map lock was leaked" if map_obj.instance_variable_get(:@lock).locked?

      begin
        ctx.call("boom")
        abort "expected RuntimeError on second call"
      rescue MiniRacer::RuntimeError => e
        abort "map was disabled after interrupted parse: #{e.backtrace.inspect}" unless e.backtrace.first.include?("retry.ts:7:3")
      end

      # A genuinely corrupt map still disables itself without masking the JS error.
      bad = ["not valid json"].pack("m0")
      ctx.eval(
        "function badBoom() { throw new Error('bad') }\n//# sourceMappingURL=data:application/json;base64,#{bad}",
        filename: "bad.js"
      )
      begin
        ctx.call("badBoom")
        abort "expected RuntimeError for bad map"
      rescue MiniRacer::RuntimeError => e
        abort "expected unmapped frame: #{e.backtrace.inspect}" unless e.backtrace.first.include?("bad.js:1:")
      end

      ctx.dispose
    RUBY

    _stdout, stderr, status =
      Open3.capture3(
        RbConfig.ruby,
        "-I#{File.expand_path("../lib", __dir__)}",
        "-e",
        script
      )
    assert status.success?, "interrupted parse test failed: #{stderr}"
  end

  def test_source_maps_with_lock_edge_cases
    skip "V8 only" unless RUBY_ENGINE == "ruby"

    source_maps_cls = MiniRacer::Context.const_get(:SourceMaps)
    mutex = Mutex.new

    # Normal acquisition yields true once and unlocks.
    calls = 0
    res =
      source_maps_cls.with_lock(mutex) do |locked|
        calls += 1
        assert locked
        assert mutex.owned?
        :ok
      end
    assert_equal :ok, res
    assert_equal 1, calls
    refute mutex.locked?

    # Recursive acquisition on same thread yields false once and keeps outer lock held.
    inner_calls = 0
    mutex.synchronize do
      inner_res =
        source_maps_cls.with_lock(mutex) do |locked|
          inner_calls += 1
          refute locked
          :recursive_fallback
        end
      assert_equal :recursive_fallback, inner_res
      assert mutex.owned?
    end
    assert_equal 1, inner_calls
    refute mutex.locked?

    # ThreadError raised inside the block must propagate and never re-run the block.
    calls = 0
    err =
      assert_raises(ThreadError) do
        source_maps_cls.with_lock(mutex) do |locked|
          calls += 1
          assert locked
          raise ThreadError, "from block"
        end
      end
    assert_equal "from block", err.message
    assert_equal 1, calls
    refute mutex.locked?

    # break inside block must run once and unlock.
    calls = 0
    val =
      source_maps_cls.with_lock(mutex) do |locked|
        calls += 1
        break :broke, locked
      end
    assert_equal [:broke, true], val
    assert_equal 1, calls
    refute mutex.locked?

    # Contended by another thread: waits and acquires.
    holding = Queue.new
    release = Queue.new
    holder =
      Thread.new do
        mutex.synchronize do
          holding << true
          release.pop
        end
      end
    holding.pop
    waiter =
      Thread.new do
        source_maps_cls.with_lock(mutex) { |locked| [locked, mutex.owned?] }
      end
    wait_until_sleeping(waiter)
    release << true
    holder.join
    assert_equal [true, true], waiter.value
    refute mutex.locked?

    # Exercise the trap-context fallback path directly as well (synchronize raises ThreadError).
    trap_mutex_cls =
      Class.new do
        def initialize(real)
          @real = real
        end

        def owned?
          @real.owned?
        end

        def try_lock
          @real.try_lock
        end

        def unlock
          @real.unlock
        end

        def synchronize
          raise ThreadError, "can't be called from trap context"
        end
      end
    trap_mutex = trap_mutex_cls.new(mutex)

    # Uncontended trap fallback: acquires via try_lock, yields true once, unlocks.
    calls = 0
    res =
      source_maps_cls.with_lock(trap_mutex) do |locked|
        calls += 1
        assert locked
        assert mutex.owned?
        :trap_ok
      end
    assert_equal :trap_ok, res
    assert_equal 1, calls
    refute mutex.locked?

    # Trap fallback with block raising ThreadError must propagate and run once.
    calls = 0
    err =
      assert_raises(ThreadError) do
        source_maps_cls.with_lock(trap_mutex) do |locked|
          calls += 1
          assert locked
          raise ThreadError, "from trap block"
        end
      end
    assert_equal "from trap block", err.message
    assert_equal 1, calls
    refute mutex.locked?

    # Contended trap fallback (held by another thread): yields false once without unlocking holder.
    holding = Queue.new
    release = Queue.new
    holder =
      Thread.new do
        mutex.synchronize do
          holding << true
          release.pop
          assert mutex.owned?
        end
      end
    holding.pop
    calls = 0
    res =
      source_maps_cls.with_lock(trap_mutex) do |locked|
        calls += 1
        refute locked
        :contended_fallback
      end
    assert_equal :contended_fallback, res
    assert_equal 1, calls
    release << true
    holder.join
    refute mutex.locked?

    # Asynchronous exceptions must never leak the mutex on either path.
    [mutex, trap_mutex].each do |target|
      40.times do
        started = Queue.new
        t =
          Thread.new do
            started << true
            loop { source_maps_cls.with_lock(target) { Thread.pass } }
          rescue Interrupt
            :interrupted
          end
        started.pop
        Thread.pass
        t.raise(Interrupt)
        assert t.join(5), "thread did not exit after async Interrupt"
        refute mutex.locked?, "mutex leaked on async exception"
      end
    end
  end

  private

  def wait_until_sleeping(thread)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
    until thread.status == "sleep"
      if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        flunk "thread did not enter sleep state (status=#{thread.status.inspect})"
      end
      sleep 0.005
    end
  end

  def context
    skip "V8 only" unless RUBY_ENGINE == "ruby"
    @context ||= MiniRacer::Context.new(source_maps: true)
  end

  def eval_error(source)
    assert_raises(MiniRacer::RuntimeError) do
      context.eval(source, filename: "bundle.js")
    end
  end

  def source_map(source, **options)
    # By default the first generated line maps to original line 7, column 3.
    JSON.generate(
      { version: 3, sources: [source], names: [], mappings: "AAME" }.merge(
        options
      )
    )
  end

  def mapped(code, source = "original.ts", charset: "", **options)
    data = [source_map(source, **options)].pack("m0")
    "#{code}\n//# sourceMappingURL=data:application/json#{charset};base64,#{data}"
  end
end
