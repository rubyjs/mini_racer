# This code used to be shared in lib/mini_racer.rb
# but was moved to the extension with https://github.com/rubyjs/mini_racer/pull/325.
# So now this is effectively duplicate logic with C/C++ code.
# Maybe one day it can be actually shared again between both backends.

module MiniRacer
  MARSHAL_STACKDEPTH_DEFAULT = (2**9) - 2
  MARSHAL_STACKDEPTH_MAX_VALUE = (2**10) - 2

  class FailedV8Conversion
    attr_reader :info
    def initialize(info)
      @info = info
    end
  end

  # helper class returned when we have a JavaScript function
  class JavaScriptFunction
    def to_s
      "JavaScript Function"
    end
  end

  class Isolate
    def initialize(snapshot = nil)
      unless snapshot.nil? || snapshot.is_a?(Snapshot)
        raise ArgumentError,
              "snapshot must be a Snapshot object, passed a #{snapshot.inspect}"
      end

      # defined in truffleruby.rb
      init_with_snapshot(snapshot)
    end
  end

  class Platform
    class << self
      def set_flags!(*args, **kwargs)
        flags_to_strings([args, kwargs]).each do |flag|
          # defined in truffleruby.rb
          set_flag_as_str!(flag)
        end
      end

      private

      def flags_to_strings(flags)
        flags.flatten.map { |flag| flag_to_string(flag) }.flatten
      end

      # normalize flags to strings, and adds leading dashes if needed
      def flag_to_string(flag)
        if flag.is_a?(Hash)
          flag.map { |key, value| "#{flag_to_string(key)} #{value}" }
        else
          str = flag.to_s
          str = "--#{str}" unless str.start_with?("--")
          str
        end
      end
    end
  end

  class Context
    INT32_MAX = (1 << 31) - 1
    UINT32_MAX = (1 << 32) - 1
    FIXNUM_MIN = -(1 << 62)
    FIXNUM_MAX = (1 << 62) - 1
    private_constant :INT32_MAX, :UINT32_MAX, :FIXNUM_MIN, :FIXNUM_MAX

    @max_memory_warning_mutex = Mutex.new
    @max_memory_warned = false

    def self.warn_max_memory_once
      should_warn =
        @max_memory_warning_mutex.synchronize do
          if @max_memory_warned
            false
          else
            @max_memory_warned = true
            true
          end
        end
      return unless should_warn

      MiniRacer.__send__(
        :log_warning,
        "mini_racer: max_memory is not enforced on TruffleRuby"
      )
    end
    private_class_method :warn_max_memory_once

    class ExternalFunction
      def initialize(name, callback, parent)
        unless String === name
          raise ArgumentError, "parent_object must be a String"
        end
        @full_name = name
        parent_object, _, @name = name.rpartition(".")
        @callback = callback
        @parent = parent
        @parent_object = parent_object.empty? ? nil : parent_object
        notify_v8
      end
    end

    def initialize(
      max_memory: nil,
      timeout: nil,
      isolate: nil,
      verbose_exceptions: false,
      raise_on_unhandled_rejection: false,
      capture_error_values: false,
      source_maps: false,
      ensure_gc_after_idle: nil,
      snapshot: nil,
      marshal_stack_depth: nil
    )
      if verbose_exceptions
        raise MiniRacer::Error,
              "verbose_exceptions is not supported on TruffleRuby"
      end
      if raise_on_unhandled_rejection
        raise MiniRacer::Error,
              "raise_on_unhandled_rejection is not supported on TruffleRuby"
      end
      unless [true, false].include?(capture_error_values)
        raise ArgumentError, "capture_error_values must be true or false"
      end
      if capture_error_values
        raise MiniRacer::Error,
              "capture_error_values is not supported on TruffleRuby"
      end
      unless [true, false].include?(source_maps)
        raise ArgumentError, "source_maps must be true or false"
      end
      if source_maps
        raise MiniRacer::Error, "source_maps is not supported on TruffleRuby"
      end
      check_init_options!(
        isolate: isolate,
        snapshot: snapshot,
        max_memory: max_memory,
        marshal_stack_depth: marshal_stack_depth,
        ensure_gc_after_idle: ensure_gc_after_idle,
        timeout: timeout
      )

      @functions = {}
      @timeout = timeout&.positive? ? timeout : nil
      @max_memory = max_memory&.positive? ? max_memory : nil
      @marshal_stack_depth = marshal_stack_depth

      # false signals it should be fetched if requested
      @isolate = isolate || false

      @ensure_gc_after_idle =
        ensure_gc_after_idle&.positive? ? ensure_gc_after_idle : nil

      if @ensure_gc_after_idle
        @last_eval = nil
        @ensure_gc_thread = nil
        @ensure_gc_mutex = Mutex.new
      end

      @disposed = false
      @state_mutex = Mutex.new
      @nesting_depth = 0
      @eval_thread = nil
      @stop_threads = []

      # defined in truffleruby.rb
      init_unsafe(isolate, snapshot)

      self.class.__send__(:warn_max_memory_once) if @max_memory
    end

    def isolate
      return @isolate if @isolate != false
      # defined in truffleruby.rb
      @isolate = create_isolate_value
    end

    def eval(str, filename: nil, **kwargs)
      is_module = kwargs.delete(:module)
      unless kwargs.empty?
        keys = kwargs.keys.map(&:inspect).join(", ")
        plural = kwargs.size > 1 ? "s" : ""
        raise ArgumentError, "unknown keyword#{plural}: #{keys}"
      end
      raise ArgumentError, "module: true requires eval_await" if is_module

      unless str.is_a?(String)
        raise TypeError, "wrong type argument #{str.class} (should be a string)"
      end
      unless filename.nil? || filename.is_a?(String)
        raise TypeError,
              "wrong type argument #{filename.class} (should be a string)"
      end

      with_execution_scope("eval") { eval_unsafe(str, filename) }
    end

    def call(function_name, *arguments)
      unless function_name.is_a?(String)
        raise TypeError,
              "wrong type argument #{function_name.class} (should be a string)"
      end

      with_execution_scope("call") { call_unsafe(function_name, *arguments) }
    end

    def eval_await(*, **)
      raise MiniRacer::Error, "eval_await is not supported on TruffleRuby"
    end

    def call_await(*, **)
      raise MiniRacer::Error, "call_await is not supported on TruffleRuby"
    end

    def dispose
      return if @state_mutex.synchronize { @disposed }

      isolate_mutex.synchronize do
        @state_mutex.synchronize do
          return if @disposed
          if @nesting_depth > 0
            raise MiniRacer::RuntimeError,
                  "context dispose: Device or resource busy"
          end
        end
        dispose_unsafe
        @state_mutex.synchronize do
          @disposed = true
          @isolate = nil # allow it to be garbage collected, if set
        end
      end
    end

    def attach(name, callback)
      unless String === name
        raise ArgumentError, "parent_object must be a String"
      end

      with_execution_scope("attach") do
        external = ExternalFunction.new(name, callback, self)
        @functions["#{name}"] = external
      end
    end

    private

    def with_execution_scope(op_name)
      outermost = false
      disposed_label = op_name == "eval" ? "eval" : "function"

      isolate_mutex.synchronize do
        @state_mutex.synchronize do
          if @disposed
            raise(
              ContextDisposedError,
              "attempted to call #{disposed_label} on a disposed context!"
            )
          end
          if @stopped
            raise MiniRacer::RuntimeError,
                  "TruffleRuby does not support #{op_name} after stop"
          end

          outermost = (@nesting_depth == 0)
          @nesting_depth += 1
          @eval_thread = Thread.current if outermost
        end

        begin
          if outermost
            timeout { yield }
          else
            yield
          end
        ensure
          stop_threads = nil
          @state_mutex.synchronize do
            if outermost
              @nesting_depth = 0
              @eval_thread = nil
              unless @stop_threads.empty?
                stop_threads = @stop_threads.dup
                @stop_threads.clear
              end
            elsif @nesting_depth > 0
              @nesting_depth -= 1
            end
          end
          stop_threads&.each(&:join)
        end
      end
    ensure
      ensure_gc_thread if outermost && @ensure_gc_after_idle
    end

    def ensure_gc_thread
      @last_eval = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @ensure_gc_mutex.synchronize do
        @ensure_gc_thread = nil if !@ensure_gc_thread&.alive?
        return if !Thread.main.alive? # avoid "can't alloc thread" exception
        @ensure_gc_thread ||=
          Thread.new do
            ensure_gc_after_idle_seconds = @ensure_gc_after_idle / 1000.0
            done = false
            while !done
              now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

              if @state_mutex.synchronize { @disposed }
                @ensure_gc_thread = nil
                break
              end

              if !@state_mutex.synchronize { @eval_thread } &&
                   ensure_gc_after_idle_seconds < now - @last_eval
                @ensure_gc_mutex.synchronize do
                  isolate_mutex.synchronize do
                    if !@state_mutex.synchronize { @eval_thread }
                      unless @state_mutex.synchronize { @disposed }
                        low_memory_notification
                      end
                      @ensure_gc_thread = nil
                      done = true
                    end
                  end
                end
              end
              sleep ensure_gc_after_idle_seconds if !done
            end
          end
      end
    end

    def timeout(&blk)
      return blk.call unless @timeout

      mutex = Mutex.new
      done = false

      rp, wp = IO.pipe

      t =
        Thread.new do
          begin
            result = rp.wait_readable(@timeout / 1000.0)
            mutex.synchronize { stop unless done } if !result
          rescue => e
            MiniRacer.__send__(
              :log_warning,
              "mini_racer: failed to terminate due to timeout: #{e.class}: #{e.message}"
            )
          end
        end

      rval = blk.call
      mutex.synchronize { done = true }

      wp.close
      wp = nil

      # ensure we do not leak a thread in state
      t.join
      t = nil

      rval
    ensure
      # exceptions need to be handled
      mutex&.synchronize { done = true }
      wp&.close
      t&.join
      rp&.close
    end

    def check_init_options!(
      isolate:,
      snapshot:,
      max_memory:,
      marshal_stack_depth:,
      ensure_gc_after_idle:,
      timeout:
    )
      assert_option_is_nil_or_a("isolate", isolate, Isolate)
      assert_option_is_nil_or_a("snapshot", snapshot, Snapshot)

      assert_integer_option(
        "max_memory",
        max_memory,
        min_value: 0,
        max_value: UINT32_MAX - 1
      )
      assert_integer_option(
        "marshal_stack_depth",
        marshal_stack_depth,
        min_value: FIXNUM_MIN,
        max_value: FIXNUM_MAX
      )
      assert_integer_option(
        "ensure_gc_after_idle",
        ensure_gc_after_idle,
        min_value: 0,
        max_value: INT32_MAX
      )
      assert_integer_option(
        "timeout",
        timeout,
        min_value: 0,
        max_value: INT32_MAX
      )

      if isolate && snapshot
        raise ArgumentError, "can only pass one of isolate and snapshot options"
      end
    end

    def assert_integer_option(option_name, object, min_value:, max_value:)
      return if object.nil?

      unless object.is_a?(Integer)
        raise TypeError,
              "wrong argument type #{object.class} (expected Integer)"
      end

      if object < min_value || object > max_value
        raise ArgumentError, "bad #{option_name}"
      end
    end

    def assert_option_is_nil_or_a(option_name, object, klass)
      unless object.nil? || object.is_a?(klass)
        raise ArgumentError,
              "#{option_name} must be a #{klass} object, passed a #{object.inspect}"
      end
    end
  end

  class Snapshot
    def initialize(str = "")
      # ensure it first can load
      ctx = nil
      begin
        ctx = MiniRacer::Context.new
        ctx.eval(str)
      rescue MiniRacer::RuntimeError, MiniRacer::ParseError => e
        raise MiniRacer::SnapshotError, e.message, e.backtrace
      ensure
        ctx&.dispose
      end

      @source = str

      # defined in truffleruby.rb
      load(str)
    end

    def warmup!(src)
      # we have to do something here
      # we are bloating memory a bit but it is more correct
      # than hitting an exception when attempting to compile invalid source
      ctx = nil
      begin
        ctx = MiniRacer::Context.new
        ctx.eval(@source)
        ctx.eval(src)
      rescue MiniRacer::RuntimeError, MiniRacer::ParseError => e
        raise MiniRacer::SnapshotError, e.message, e.backtrace
      ensure
        ctx&.dispose
      end

      warmup_unsafe!(src)
    end
  end
end
