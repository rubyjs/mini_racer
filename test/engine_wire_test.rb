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
      "\x00\x01\x02\x03\x04\x05\x06\x07".b,
      context.eval(
        "new Uint8Array(new Uint8Array([0,1,2,3,4,5,6,7]).buffer, 2, 4)"
      )
    )
    assert_equal(
      "\x01\x02\x03\x04\x05\x06\x07\x08".b,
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

      assert_equal "\x00".b * 16,
                   context.eval("new #{type}(new ArrayBuffer(16), 8, 1)"),
                   type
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
    assert_equal "\x09\x08\x07\x06".b, rab_result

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

    # Every view maps to the full backing string, but V8 assigns each its own ID.
    assert_equal ["ABCD".b] * 5, result.first(5)
    assert_same result[0], result[3]
    assert_same result[2], result[4]
    assert_equal({ "answer" => 42 }, result[5])
    assert_same result[5], result[6]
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
