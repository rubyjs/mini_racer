# frozen_string_literal: true

require "test_helper"
require "json"
require "open3"
require "rbconfig"
require "tempfile"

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

  private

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
