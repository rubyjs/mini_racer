# frozen_string_literal: true

require "test_helper"
require "open3"
require "rbconfig"

class MiniRacerEngineWireTest < Minitest::Test
  def setup
    skip "V8 wire format is specific to CRuby" unless RUBY_ENGINE == "ruby"
  end

  def run_ruby_script(script)
    Open3.capture3(
      RbConfig.ruby,
      "-I#{File.expand_path("../lib", __dir__)}",
      "-rmini_racer",
      "-e",
      script
    )
  end

  def test_format16_array_buffer_views_and_resizable_lengths
    context = MiniRacer::Context.new

    assert_equal(
      "\x02\x03\x04\x05".b,
      context.eval(
        "new Uint8Array(new Uint8Array([0,1,2,3,4,5,6,7]).buffer, 2, 4)"
      )
    )
    assert_equal(
      "\x04\x05".b,
      context.eval(
        "new DataView(new Uint8Array([1,2,3,4,5,6,7,8]).buffer, 3, 2)"
      )
    )
    %w[
      Int8Array
      Uint8Array
      Uint8ClampedArray
      Int16Array
      Uint16Array
      Int32Array
      Uint32Array
      Float16Array
      Float32Array
      Float64Array
      BigInt64Array
      BigUint64Array
    ].each do |type|
      if type == "Float16Array" &&
           !context.eval("typeof Float16Array === 'function'")
        next
      end

      result = context.eval(<<~JS)
        (() => {
          const buffer = Uint8Array.from({length: 16}, (_, i) => i).buffer;
          return [new #{type}(buffer, 8, 1), #{type}.BYTES_PER_ELEMENT];
        })()
      JS
      assert_equal [*8...(8 + result[1])].pack("C*"), result[0], type
    end

    # Format 16 widens ArrayBuffer and view lengths/maxByteLength to 64-bit varints.
    # Stay below V8's sandbox kMaxSafeBufferSizeForSandbox (32 GiB - 1) while
    # exceeding uint32_t max (4 GiB) to exercise >32-bit varint decoding.
    rab_result = context.eval(<<~JS)
          (() => {
            const rab = new ArrayBuffer(4, { maxByteLength: 5 * 1024 * 1024 * 1024 });
            const view = new Uint8Array(rab);
            view.set([9, 8, 7, 6]);
            return new Uint8Array(rab, 1, 2);
          })()
        JS
    assert_equal "\x08\x07".b, rab_result

    if context.eval(
         "typeof ArrayBuffer.prototype.transferToImmutable === 'function'"
       )
      imm_result = context.eval(<<~JS)
          (() => {
            const ab = new ArrayBuffer(4);
            new Uint8Array(ab).set([4, 3, 2, 1]);
            return ab.transferToImmutable();
          })()
        JS
      assert_equal "\x04\x03\x02\x01".b, imm_result
    end
  ensure
    context&.dispose
  end

  def test_buffer_and_view_references_preserve_object_ids
    context = MiniRacer::Context.new
    result = context.eval(<<~JS)
      const buffer = new ArrayBuffer(4, { maxByteLength: 8 });
      const bytes = new Uint8Array(buffer);
      bytes.set([65, 66, 67, 68]);
      const view = new DataView(buffer, 1, 2);
      const obj = { answer: 42 };
      [bytes, buffer, view, bytes, view, obj, obj];
    JS

    # V8 assigns the buffer and each view their own ID.
    assert_equal %w[ABCD ABCD BC ABCD BC].map(&:b), result.first(5)
    result.first(5).each { |s| assert_equal Encoding::BINARY, s.encoding }
    refute_same result[0], result[1]
    assert_same result[0], result[3]
    assert_same result[2], result[4]
    assert_equal({ "answer" => 42 }, result[5])
    assert_same result[5], result[6]
  ensure
    context&.dispose
  end

  def test_views_have_only_their_own_bytes
    context = MiniRacer::Context.new
    context.eval(<<~JS)
      const fixed = Uint8Array.from({length: 10}, (_, i) => i).buffer;
      const resizable = new ArrayBuffer(10, { maxByteLength: 64 });
      new Uint8Array(resizable).set(new Uint8Array(fixed));
    JS
    {
      "new Uint8Array(BUFFER)" => 0...10,
      "new Uint8Array(BUFFER, 10)" => 10...10,
      "new Uint8Array(BUFFER, 4, 0)" => 4...4,
      "new Uint8Array(BUFFER, 3)" => 3...10,
      "new Uint8Array(BUFFER, 0, 3)" => 0...3,
      "new DataView(BUFFER)" => 0...10,
      "new DataView(BUFFER, 9)" => 9...10,
      "new DataView(BUFFER, 10)" => 10...10,
      "new DataView(BUFFER, 1, 7)" => 1...8,
      "new Int16Array(BUFFER, 2, 3)" => 2...8,
      "new Uint8Array(BUFFER).subarray(2, 5)" => 2...5
    }.each do |js, bytes|
      %w[fixed resizable].each do |buffer|
        view = js.sub("BUFFER", buffer)
        expected = bytes.to_a.pack("C*")
        assert_equal expected, context.eval(view), view
        # Here V8 refers back to the buffer.
        assert_equal [[*0...10].pack("C*"), expected],
                     context.eval("[#{buffer}, #{view}]"),
                     view
      end
    end

    # These follow the length of the buffer, but only by whole elements.
    assert_equal [*0...8].pack("C*"), context.eval("new Uint32Array(resizable)")
    assert_equal [*4...8].pack("C*"),
                 context.eval("[new Uint32Array(resizable, 4)]").first
    assert_equal [[*0...12], [*4...12]].map { |a| a.pack("C*") },
                 context.eval(<<~JS)
                   (() => {
                     const words = new Uint32Array(resizable, 4);
                     resizable.resize(12);
                     new Uint8Array(resizable).set([10, 11], 10);
                     return [resizable, words];
                   })()
                 JS
  ensure
    context&.dispose
  end

  def test_views_of_the_same_buffer_are_separate_strings
    context = MiniRacer::Context.new
    buffer, whole, part = context.eval(<<~JS)
        (b => [b, new Uint8Array(b), new Uint8Array(b, 1)])(
          new Uint8Array(100).fill(65).buffer
        )
      JS
    whole << "!"
    part.setbyte(0, 66)
    assert_equal ["A" * 100, ("A" * 100) + "!", "B" + ("A" * 98)],
                 [buffer, whole, part]
  ensure
    context&.dispose
  end

  # A getter can shrink the buffer after V8 wrote it, but before it writes the view.
  def test_view_that_does_not_match_its_buffer
    context = MiniRacer::Context.new
    assert_raises(MiniRacer::RuntimeError) { context.eval(<<~JS) }
        (() => {
          const buffer = new ArrayBuffer(4, { maxByteLength: 16 });
          return [buffer, { get view() {
            buffer.resize(16);
            return new Uint8Array(buffer, 8, 8);
          }}];
        })()
      JS
    assert_equal 2, context.eval("1 + 1")
  ensure
    context&.dispose
  end

  def test_ruby_references_after_binary_and_date_arguments
    context = MiniRacer::Context.new
    context.eval(<<~JS)
      function check(bytes, date, a, b) {
        return bytes instanceof Uint8Array && date instanceof Date && a === b;
      }
    JS
    obj = { "answer" => 42 }
    assert context.call(
             "check",
             MiniRacer::Binary.new("ab"),
             Time.at(0),
             obj,
             obj
           )
  ensure
    context&.dispose
  end

  def test_sparse_indices_across_the_compressed_small_integer_boundary
    context = MiniRacer::Context.new
    result = context.eval(<<~JS)
      const sparse = [];
      sparse[0x3fffffff] = 1;
      sparse[0x40000000] = 2;
      sparse[0xfffffffe] = 3;
      sparse.label = "ignored";
      const obj = { answer: 42 };
      [sparse, obj, obj];
    JS
    assert_equal [1, 2, 3], result[0]
    assert_same result[1], result[2]
  ensure
    context&.dispose
  end

  def test_wrapped_values_and_references_with_two_byte_strings
    context = MiniRacer::Context.new
    assert_equal "日本語", context.eval('new String("日本語")')
    assert_equal "日本語", context.eval("/日本語/u")
    values = context.eval(<<~JS)
      const error = new Error("語");
      error.cause = error;
      const values = [Object(false), Object(3.5), Object(-42n), Object("語"),
                      /語/, new Date(0), error];
      [values, ...values];
    JS
    originals = values.shift
    assert_equal [false, 3.5, -42, "語", "語", Time.at(0)], originals.first(6)
    assert_instance_of MiniRacer::ScriptError, originals.last
    assert_same originals.last, originals.last.cause
    originals.zip(values) { |original, ref| assert_same original, ref }
  ensure
    context&.dispose
  end

  def test_strings_with_a_character_around_the_ascii_limit
    context = MiniRacer::Context.new
    context.eval(<<~'JS')
      function strings(length) {
        const all = ["a".repeat(length)]
        for (const c of "\0\x7F\x80\xFF") {
          for (let i = 0; i < length; i++)
            all.push("a".repeat(i) + c + "a".repeat(length - i - 1))
        }
        return [all, Object.fromEntries(all.map(s => [s, s]))]
      }
    JS

    [0, 1, 7, 8, 9, 16, 33].each do |length|
      expected = ["a" * length]
      "\0\u007F\u0080\u00FF".each_char do |c|
        length.times { |i| expected << ("a" * length).tap { |s| s[i] = c } }
      end
      strings, object = context.call("strings", length)

      assert_equal expected, strings
      assert_equal expected.to_h { |s| [s, s] }, object
      values = strings + object.values
      assert values.none?(&:frozen?)
      assert_equal [Encoding::UTF_8],
                   (values + object.keys).map(&:encoding).uniq
    end
  ensure
    context&.dispose
  end

  def test_equal_strings_in_a_result_are_separate
    context = MiniRacer::Context.new
    result = context.eval("[{name: 'name'}, {name: 'name'}, 'name']")
    result[0]["name"] << "!"
    assert_equal [{ "name" => "name!" }, { "name" => "name" }, "name"], result
  ensure
    context&.dispose
  end

  # Hashes freeze their string keys, but the reference to this one is a value.
  def test_string_object_that_is_also_a_map_key_is_not_frozen
    context = MiniRacer::Context.new
    map, string =
      context.eval("(s => [new Map([[s, 1]]), s])(new String('key'))")
    string << "!"
    assert_equal [{ "key" => 1 }, "key!"], [map, string]
  ensure
    context&.dispose
  end

  def test_ascii_strings_are_allocated_once
    context = MiniRacer::Context.new
    context.eval(<<~JS)
      var rows = Array.from({length: 1000}, (_, i) => ({name: "row " + i}))
    JS
    context.eval("rows")
    before = GC.stat(:total_allocated_objects)
    rows = context.eval("rows")
    allocated = GC.stat(:total_allocated_objects) - before

    assert_equal({ "name" => "row 999" }, rows.last)
    # Each row is a Hash and a String. The key is the same object in all of them.
    assert_operator allocated, :<, 2100
  ensure
    context&.dispose
  end

  def test_binary_roundtrip_and_callback_metadata
    context = MiniRacer::Context.new
    payload = (0..255).map(&:chr).join.b
    context.attach("echo_bin", ->(data) { MiniRacer::Binary.new(data) })
    context.attach("empty_bin", -> { MiniRacer::Binary.new("".b) })

    assert_equal payload, context.eval(<<~JS)
                   (() => {
                     const input = new Uint8Array(256);
                     for (let i = 0; i < 256; i++) input[i] = i;
                     const echoed = echo_bin(input);
                     if (!(echoed instanceof Uint8Array) || echoed.byteLength !== 256) {
                       throw new Error("bad echoed Uint8Array");
                     }
                     const empty = empty_bin();
                     if (!(empty instanceof Uint8Array) || empty.byteLength !== 0) {
                       throw new Error("bad empty Uint8Array");
                     }
                     return echoed;
                   })()
                 JS
  ensure
    context&.dispose
  end

  def test_snapshot_layout_and_readonly_checksum_validation
    stdout, stderr, status = run_ruby_script(<<~'RUBY')
      require "zlib"

      snap = MiniRacer::Snapshot.new("function greet(x) { return 'hi ' + x; }")
      snap.warmup!("greet('world')")
      valid = snap.dump.dup

      ctx = MiniRacer::Context.new(snapshot: MiniRacer::Snapshot.load(valid))
      raise "warmup failed" unless ctx.eval("greet('ruby')") == "hi ruby"
      ctx.dispose

      context_count = valid.byteslice(0, 4).unpack1("V")
      ptr_size = [0].pack("J").bytesize
      ro_offset = (88 + context_count * 4 + ptr_size - 1) & ~(ptr_size - 1)
      startup_offset = valid.byteslice(80, 4).unpack1("V")
      shared_offset = valid.byteslice(84, 4).unpack1("V")

      bad_ro_checksum = valid.dup
      bad_ro_checksum.setbyte(12, bad_ro_checksum.getbyte(12) ^ 1)
      bad_ro_checksum[8, 4] = [Zlib.adler32(bad_ro_checksum.byteslice(12..), 0)].pack("V")

      zero_ro = valid.dup
      zero_ro[80, 4] = [ro_offset].pack("V")
      zero_ro[8, 4] = [Zlib.adler32(zero_ro.byteslice(12..), 0)].pack("V")

      zero_startup = valid.dup
      zero_startup[84, 4] = [startup_offset].pack("V")
      zero_startup[8, 4] = [Zlib.adler32(zero_startup.byteslice(12..), 0)].pack("V")

      zero_shared = valid.dup
      zero_shared[88, 4] = [shared_offset].pack("V")
      zero_shared[8, 4] = [Zlib.adler32(zero_shared.byteslice(12..), 0)].pack("V")

      [
        ["ro_checksum", bad_ro_checksum],
        ["zero_ro", zero_ro],
        ["zero_startup", zero_startup],
        ["zero_shared", zero_shared]
      ].each do |label, blob|
        begin
          loaded = MiniRacer::Snapshot.load(blob)
          MiniRacer::Context.new(snapshot: loaded)
          puts "#{label}: accepted"
        rescue MiniRacer::SnapshotError
          puts "#{label}: rejected"
        end
      end
    RUBY

    assert status.is_a?(Process::Status) && status.success?, <<~MSG
      snapshot validation subprocess failed
      stdout:
      #{stdout}
      stderr:
      #{stderr}
    MSG
    assert_equal 4, stdout.lines.grep(/rejected/).length, stdout
  end
end
