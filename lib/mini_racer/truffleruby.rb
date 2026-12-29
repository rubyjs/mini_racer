# frozen_string_literal: true

require "date"
require "monitor"
require_relative "shared"

module MiniRacer
  class Context
    MAX_SAFE_INTEGER = (1 << 53) - 1
    MIN_SAFE_INTEGER = -MAX_SAFE_INTEGER
    EPOCH = Time.utc(1970).freeze
    private_constant :MAX_SAFE_INTEGER, :MIN_SAFE_INTEGER, :EPOCH

    HELPERS_JS = <<~JS
      (() => {
        const _Object = Object;
        const _Array = Array;
        const _Date = Date;
        const _Map = Map;
        const _Set = Set;
        const _RegExp = RegExp;
        const _ArrayBuffer = ArrayBuffer;
        const _isView = ArrayBuffer.isView;
        const _Uint8Array = Uint8Array;
        const _DataView = DataView;
        const _BigInt = BigInt;
        const _Boolean = Boolean;
        const _ReferenceError = ReferenceError;
        const _TypeError = TypeError;
        const _call = Function.prototype.call;
        const _reflectApply = Reflect.apply;
        const _strIndexOf = _call.bind(String.prototype.indexOf);
        const _strSlice = _call.bind(String.prototype.slice);
        const _dateGetTime = _call.bind(Date.prototype.getTime);
        const _symbolDescription = _call.bind(
          Object.getOwnPropertyDescriptor(Symbol.prototype, "description").get
        );
        const _regexpSource = _call.bind(
          Object.getOwnPropertyDescriptor(RegExp.prototype, "source").get
        );
        const _abDetachedDesc = Object.getOwnPropertyDescriptor(
          ArrayBuffer.prototype,
          "detached"
        );
        const _abDetached = _abDetachedDesc ? _call.bind(_abDetachedDesc.get) : null;
        const _taProto = Object.getPrototypeOf(Uint8Array.prototype);
        const _taBuffer = _call.bind(
          Object.getOwnPropertyDescriptor(_taProto, "buffer").get
        );
        const _taByteOffset = _call.bind(
          Object.getOwnPropertyDescriptor(_taProto, "byteOffset").get
        );
        const _taByteLength = _call.bind(
          Object.getOwnPropertyDescriptor(_taProto, "byteLength").get
        );
        const _dvBuffer = _call.bind(
          Object.getOwnPropertyDescriptor(DataView.prototype, "buffer").get
        );
        const _dvByteOffset = _call.bind(
          Object.getOwnPropertyDescriptor(DataView.prototype, "byteOffset").get
        );
        const _dvByteLength = _call.bind(
          Object.getOwnPropertyDescriptor(DataView.prototype, "byteLength").get
        );
        const _booleanValueOf = _call.bind(Boolean.prototype.valueOf);
        const _bigIntValueOf = _call.bind(BigInt.prototype.valueOf);
        const _mapIteratorProto = Object.getPrototypeOf(new _Map().entries());
        const _isPrototypeOf = _call.bind(Object.prototype.isPrototypeOf);

        return {
          newObject: () => new _Object(),
          newArray: (size) => new _Array(size),
          newDate: (ms) => new _Date(ms),
          newUint8Array: (bytes) => new _Uint8Array(bytes),
          newBigInt: (hex, neg) => {
            const v = _BigInt("0x" + hex);
            return neg ? -v : v;
          },
          isDate: (x) => x instanceof _Date,
          isMap: (x) => x instanceof _Map,
          isMapIterator: (x) => _isPrototypeOf(_mapIteratorProto, x),
          isSet: (x) => x instanceof _Set,
          isRegExp: (x) => x instanceof _RegExp,
          isSymbol: (x) => typeof x === "symbol",
          isArrayBuffer: (x) => x instanceof _ArrayBuffer,
          isArrayBufferDetached: (x) => (_abDetached ? _abDetached(x) : false),
          isArrayBufferView: (x) => _isView(x),
          viewInfo: (x) => {
            const isDv = x instanceof _DataView;
            const buf = isDv ? _dvBuffer(x) : _taBuffer(x);
            if (!(buf instanceof _ArrayBuffer)) return null;
            if (_abDetached && _abDetached(buf)) return false;
            const offset = isDv ? _dvByteOffset(x) : _taByteOffset(x);
            const length = isDv ? _dvByteLength(x) : _taByteLength(x);
            return [buf, offset, length];
          },
          isBoxedBoolean: (x) => x instanceof _Boolean,
          unboxBoolean: (x) => _booleanValueOf(x),
          isBoxedBigInt: (x) => x instanceof _BigInt,
          unboxBigInt: (x) => _bigIntValueOf(x),
          dateGetTime: (x) => _dateGetTime(x),
          symbolDescription: (x) => {
            const r = _symbolDescription(x);
            return r === undefined ? "undefined" : r;
          },
          regexpSource: (x) => _regexpSource(x),
          callTarget: (name, args) => {
            let receiver = globalThis;
            let target = globalThis;
            let start = 0;
            while (true) {
              const dot = _strIndexOf(name, ".", start);
              const key =
                dot === -1 ? _strSlice(name, start) : _strSlice(name, start, dot);
              if (target == null) {
                throw new _ReferenceError(name + " is not defined");
              }
              receiver = target;
              target = target[key];
              if (dot === -1) break;
              start = dot + 1;
            }
            if (target === undefined) {
              throw new _ReferenceError(name + " is not defined");
            }
            if (typeof target !== "function") {
              throw new _TypeError(name + " is not a function");
            }
            return _reflectApply(target, receiver, args);
          },
          attach: (name, fn) => {
            let target = globalThis;
            let start = 0;
            while (true) {
              const dot = _strIndexOf(name, ".", start);
              if (dot === -1) {
                target[_strSlice(name, start)] = fn;
                return;
              }
              const key = _strSlice(name, start, dot);
              let val = target[key];
              if (
                (typeof val !== "object" && typeof val !== "function") ||
                val === null
              ) {
                val = {};
                target[key] = val;
              }
              target = val;
              start = dot + 1;
            }
          }
        };
      })();
    JS
    private_constant :HELPERS_JS

    class ExternalFunction
      private

      def notify_v8
        wrapped =
          lambda do |*args|
            seen = {}.compare_by_identity
            converted =
              args.map { |arg| @parent.send(:convert_js_to_ruby, arg, seen) }
            begin
              result = @callback.call(*converted)
            rescue Polyglot::ForeignException => e
              err = RuntimeError.new(e.message)
              err.set_backtrace(e.backtrace)
              raise err, cause: nil
            end
            @parent.send(:convert_ruby_to_js, result)
          end

        @parent.send(:attach_unsafe, @full_name, wrapped)
      end
    end

    def heap_stats
      raise ContextDisposedError if @state_mutex.synchronize { @disposed }
      {
        total_physical_size: 0,
        total_heap_size_executable: 0,
        total_heap_size: 0,
        used_heap_size: 0,
        heap_size_limit: 0
      }
    end

    def stop
      same_thread = false
      @state_mutex.synchronize do
        raise ContextDisposedError if @disposed
        return nil unless @nesting_depth > 0
        return nil if @stopped

        @stopped = true
        same_thread = (@eval_thread == Thread.current)
      end

      if same_thread
        ready = Queue.new
        stopper =
          Thread.new do
            ready.pop
            @context.stop
          rescue StandardError
            nil
          end
        @state_mutex.synchronize { @stop_threads << stopper }
        ready << true
        stopper.join
      else
        @context.stop
      end
      nil
    end

    def low_memory_notification
      GC.start
    end

    private

    @context_initialized = false
    @use_strict = false

    def init_unsafe(isolate, snapshot)
      unless defined?(Polyglot::InnerContext)
        raise "TruffleRuby #{RUBY_ENGINE_VERSION} does not have support for inner contexts, use a more recent version"
      end

      if TruffleRuby.native?
        raise "You need the TruffleRuby JVM Standalone for mini_racer because it is not possible to install the js component in the the Native standalone"
      end

      unless Polyglot.languages.include? "js"
        raise "The language 'js' is not available, you need to install the 'js' component.\nSee https://github.com/oracle/truffleruby/blob/master/doc/user/polyglot.md#installing-other-languages"
      end

      @context =
        Polyglot::InnerContext.new(
          on_cancelled: -> do
            raise ScriptTerminatedError,
                  "JavaScript was terminated (either by timeout or explicitly)",
                  cause: nil
          end
        )
      Context.instance_variable_set(:@context_initialized, true)
      @isolate_mutex = Monitor.new
      @stopped = false
      @has_entered = false
      isolate.instance_variable_set(:@snapshot, snapshot) if isolate && snapshot
      if snapshot
        @snapshot = snapshot
      elsif isolate
        @snapshot = isolate.instance_variable_get(:@snapshot)
      else
        @snapshot = nil
      end

      helpers = @context.eval("js", HELPERS_JS, "(mini_racer)")
      @js_new_object_func = helpers[:newObject]
      @js_new_array_func = helpers[:newArray]
      @js_new_date_func = helpers[:newDate]
      @js_new_uint8array_func = helpers[:newUint8Array]
      @js_new_bigint_func = helpers[:newBigInt]
      @is_time_func = helpers[:isDate]
      @is_map_func = helpers[:isMap]
      @is_map_iterator_func = helpers[:isMapIterator]
      @is_set_func = helpers[:isSet]
      @is_regexp_func = helpers[:isRegExp]
      @is_symbol_func = helpers[:isSymbol]
      @is_array_buffer_func = helpers[:isArrayBuffer]
      @is_array_buffer_detached_func = helpers[:isArrayBufferDetached]
      @is_array_buffer_view_func = helpers[:isArrayBufferView]
      @js_view_info_func = helpers[:viewInfo]
      @is_boxed_boolean_func = helpers[:isBoxedBoolean]
      @js_unbox_boolean_func = helpers[:unboxBoolean]
      @is_boxed_bigint_func = helpers[:isBoxedBigInt]
      @js_unbox_bigint_func = helpers[:unboxBigInt]
      @js_date_to_time_func = helpers[:dateGetTime]
      @js_symbol_to_symbol_func = helpers[:symbolDescription]
      @js_regexp_source_func = helpers[:regexpSource]
      @js_call_target_func = helpers[:callTarget]
      @js_attach_func = helpers[:attach]
    end

    def dispose_unsafe
      @context.close
    end

    def ensure_snapshot_loaded(filename = nil)
      return if @has_entered

      if @snapshot
        snapshot_src = encode(@snapshot.instance_variable_get(:@source))
        translate do
          eval_in_context(snapshot_src, filename)
          nil
        end
      end
      @has_entered = true
    end

    def eval_unsafe(str, filename)
      ensure_snapshot_loaded(filename)
      str = encode(str)
      translate { eval_in_context(str, filename) }
    end

    def call_unsafe(function_name, *arguments)
      ensure_snapshot_loaded
      translate do
        @js_call_target_func.call(
          convert_ruby_to_js(encode(function_name)),
          convert_ruby_to_js(arguments)
        )
      end
    end

    def attach_unsafe(full_name, wrapped)
      ensure_snapshot_loaded
      translate do
        @js_attach_func.call(convert_ruby_to_js(encode(full_name)), wrapped)
        nil
      end
    end

    def create_isolate_value
      # Returning a dummy object since TruffleRuby does not have a 1-1 concept with isolate.
      # However, code and ASTs are shared between contexts.
      Isolate.new
    end

    def isolate_mutex
      @isolate_mutex
    end

    def translate
      convert_js_to_ruby yield
    rescue Polyglot::ForeignException => e
      translate_js_error(e)
    end

    def translate_js_error(e)
      message = e.message
      if message && message.start_with?("SyntaxError:")
        error_class = MiniRacer::ParseError
      elsif e.is_a?(MiniRacer::ScriptTerminatedError)
        error_class = MiniRacer::ScriptTerminatedError
      else
        error_class = MiniRacer::RuntimeError
      end

      if error_class == MiniRacer::RuntimeError
        stack = ""
        bls =
          e.backtrace_locations&.select do |bl|
            bl.respond_to?(:source_location) &&
              bl.source_location&.language == "js"
          end
        if bls && !bls.empty?
          if "(eval)" != bls[0].path
            stack = " at #{bls[0]}\n" + bls[1..].map(&:to_s).join("\n")
          else
            stack = bls.map(&:to_s).join("\n")
          end
        end
        raise error_class.new(message, stack), cause: nil
      else
        raise error_class, message, e.backtrace, cause: nil
      end
    end

    def convert_js_to_ruby(value, seen = nil)
      case value
      when true, false, Integer
        return value
      when Float
        # match the C extension: integral doubles convert to Ruby Integers
        return value.finite? && value == value.truncate ? value.to_i : value
      when String
        return value.dup
      end

      return nil if value.nil?
      return MiniRacer::JavaScriptFunction.new if value.respond_to?(:call)
      return value.to_str.dup if value.respond_to?(:to_str)
      return seen[value] if seen&.key?(value)

      if Truffle::Interop.number?(value)
        if Truffle::Interop.fits_in_big_integer?(value)
          return Truffle::Interop.as_big_integer(value)
        end
        d = Truffle::Interop.as_double(value)
        return d.finite? && d == d.truncate ? d.to_i : d
      end

      if Polyglot::ForeignException === value
        exc = MiniRacer::ScriptError.new(value.message)
        exc.set_backtrace(value.backtrace)
        return exc
      end

      if array_buffer?(value)
        return {} if @is_array_buffer_detached_func.call(value)
        size = Truffle::Interop.buffer_size(value)
        return size == 0 ? "".b : Truffle::Interop.read_buffer(value, 0, size)
      end

      if array_buffer_view?(value)
        info = @js_view_info_func.call(value)
        if info
          buf, offset, length = info[0], info[1], info[2]
          return(
            if length == 0
              "".b
            else
              Truffle::Interop.read_buffer(buf, offset, length)
            end
          )
        elsif info.nil? && value.respond_to?(:to_ary)
          seen ||= {}.compare_by_identity
          h = {}
          seen[value] = h
          value.to_ary.each_with_index do |v, i|
            h[i.to_s] = convert_js_to_ruby(v, seen)
          end
          return h
        else
          return {}
        end
      end

      if value.respond_to?(:to_ary)
        seen ||= {}.compare_by_identity
        ary = []
        seen[value] = ary
        value.to_ary.each do |e|
          ary << convert_js_to_ruby(e, seen) unless e.respond_to?(:call)
        end
        return ary
      end

      if time?(value)
        js_date_to_time(value)
      elsif symbol?(value)
        js_symbol_to_symbol(value)
      elsif regexp?(value)
        @js_regexp_source_func.call(value).to_str.dup
      elsif set?(value)
        seen ||= {}.compare_by_identity
        ary = []
        seen[value] = ary
        value.each do |e|
          ary << convert_js_to_ruby(e, seen) unless e.respond_to?(:call)
        end
        ary
      elsif map?(value)
        js_map_to_hash(value, seen)
      elsif map_iterator?(value)
        seen ||= {}.compare_by_identity
        value.map { |e| convert_js_to_ruby(e, seen) }
      elsif @is_boxed_boolean_func.call(value)
        @js_unbox_boolean_func.call(value)
      elsif @is_boxed_bigint_func.call(value)
        Truffle::Interop.as_big_integer(@js_unbox_bigint_func.call(value))
      else
        seen ||= {}.compare_by_identity
        h = {}
        seen[value] = h
        value.instance_variables.each do |member|
          v = value[member]
          h[member.to_s] = convert_js_to_ruby(v, seen) unless v.respond_to?(
            :call
          )
        end
        h
      end
    end

    def map?(value)
      @is_map_func.call(value)
    end

    def map_iterator?(value)
      @is_map_iterator_func.call(value)
    end

    def set?(value)
      @is_set_func.call(value)
    end

    def regexp?(value)
      @is_regexp_func.call(value)
    end

    def time?(value)
      @is_time_func.call(value)
    end

    def symbol?(value)
      @is_symbol_func.call(value)
    end

    def array_buffer?(value)
      @is_array_buffer_func.call(value)
    end

    def array_buffer_view?(value)
      @is_array_buffer_view_func.call(value)
    end

    def js_date_to_time(value)
      millis = @js_date_to_time_func.call(value)
      (EPOCH + Rational(millis, 1000)).getlocal
    end

    def js_symbol_to_symbol(value)
      @js_symbol_to_symbol_func.call(value).to_s.to_sym
    end

    def js_map_to_hash(map, seen = nil)
      seen ||= {}.compare_by_identity
      h = {}
      seen[map] = h
      needs_rehash = false
      map.each do |key, value|
        next if key.respond_to?(:call) || value.respond_to?(:call)
        rk = convert_js_to_ruby(key, seen)
        rv = convert_js_to_ruby(value, seen)
        needs_rehash = true if rk.is_a?(Hash) || rk.is_a?(Array)
        h[rk] = rv
      end
      h.rehash if needs_rehash
      h
    end

    def js_new_date(value)
      @js_new_date_func.call(value)
    end

    def js_new_array(size)
      @js_new_array_func.call(size)
    end

    def js_new_bigint(value)
      @js_new_bigint_func.call(
        Truffle::Interop.as_truffle_string(value.abs.to_s(16)),
        value < 0
      )
    end

    def convert_ruby_to_js(value, seen = nil)
      case value
      when nil, true, false, Float
        value
      when Integer
        if value < MIN_SAFE_INTEGER || value > MAX_SAFE_INTEGER
          js_new_bigint(value)
        else
          value
        end
      when Array
        seen ||= {}.compare_by_identity
        return seen[value] if seen.key?(value)
        ary = js_new_array(value.size)
        seen[value] = ary
        value.each_with_index { |v, i| ary[i] = convert_ruby_to_js(v, seen) }
        ary
      when Hash
        seen ||= {}.compare_by_identity
        return seen[value] if seen.key?(value)
        h = @js_new_object_func.call
        seen[value] = h
        value.each_pair do |k, v|
          h[convert_ruby_to_js(k.to_s)] = convert_ruby_to_js(v, seen)
        end
        h
      when String, Symbol
        Truffle::Interop.as_truffle_string value
      when Time
        js_new_date(value.to_f * 1000)
      when MiniRacer::Binary
        @js_new_uint8array_func.call(value.data.bytes)
      else
        if (defined?(::DateTime) && value.is_a?(::DateTime)) ||
             (defined?(::Date) && value.instance_of?(::Date))
          js_new_date(value.to_time.to_f * 1000)
        else
          "Undefined Conversion"
        end
      end
    end

    def encode(string)
      raise ArgumentError unless string
      string.encode(::Encoding::UTF_8)
    end

    class_eval <<-'RUBY', "(mini_racer)", 1
        def eval_in_context(code, file = nil); code = ('"use strict";' + code) if Context.instance_variable_get(:@use_strict); @context.eval('js', code, file || '(mini_racer)'); end
    RUBY
  end

  class Isolate
    def init_with_snapshot(snapshot)
      # TruffleRuby does not have a 1-1 concept with isolate.
      # However, isolate can hold a snapshot, and code and ASTs are shared between contexts.
      @snapshot = snapshot
    end
  end

  class Platform
    def self.set_flag_as_str!(flag)
      unless flag.is_a?(String)
        raise TypeError,
              "wrong type argument #{flag.class} (should be a string)"
      end
      raise ArgumentError, "flag contains NUL byte" if flag.include?("\0")
      # the C extension normalizes flags into a 256 byte "--flag" buffer
      normalized = flag.start_with?("--") ? flag : "--#{flag}"
      raise ArgumentError, "flag too long" if normalized.bytesize >= 256
      if Context.instance_variable_get(:@context_initialized)
        raise MiniRacer::PlatformAlreadyInitialized,
              "The platform is already initialized."
      end
      if "--use_strict" == flag
        Context.instance_variable_set(:@use_strict, true)
      end
    end
  end

  class Snapshot
    def load(str)
      unless str.is_a?(String)
        raise TypeError, "wrong type argument #{str.class} (should be a string)"
      end
      # Intentionally noop since TruffleRuby mocks the snapshot API
    end

    def warmup_unsafe!(src)
      unless src.is_a?(String)
        raise TypeError, "wrong type argument #{src.class} (should be a string)"
      end
      # Intentionally noop since TruffleRuby mocks the snapshot API
      # by replaying snapshot source before the first eval/call
      self
    end
  end
end
