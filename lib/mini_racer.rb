require "mini_racer/version"

module MiniRacer
  class Binary
    attr_reader :data

    def initialize(data)
      unless data.is_a?(String)
        raise TypeError, "wrong argument type #{data.class} (expected String)"
      end
      @data = data
    end
  end
end

if RUBY_ENGINE == "truffleruby"
  require "mini_racer/truffleruby"
else
  require "mini_racer_extension"
end

require "io/wait"

module MiniRacer
  class Error < ::StandardError
  end

  class ContextDisposedError < Error
  end
  class PlatformAlreadyInitialized < Error
  end
  class PauseTimeoutError < Error
  end
  class ForkError < Error
  end

  class EvalError < Error
    # A copy of the thrown value, see Context.new(capture_error_values: true)
    attr_reader :error_value

    # Tells a captured null or undefined from no capture
    def error_value_captured?
      instance_variable_defined?(:@error_value)
    end
  end
  class ParseError < EvalError
  end
  class ScriptTerminatedError < EvalError
  end
  class V8OutOfMemoryError < EvalError
  end

  class RuntimeError < EvalError
    def initialize(message, stack = "", source_maps = nil)
      @frames = stack.split("\n").map { "JavaScript #{_1.strip}" }
      @frames.map! { |frame| source_maps.resolve(frame) } if source_maps
      super(message)
    end

    def backtrace
      frames = super
      @frames + frames unless frames.nil?
    end
  end

  singleton_class.attr_accessor :logger
  self.logger = Kernel

  def self.log_warning(message)
    target = logger
    begin
      target&.warn(message)
    rescue StandardError
      # A broken logger must not replace the error we're reporting.
      return if Kernel.equal?(target)
      target = Kernel
      retry
    end
  end
  private_class_method :log_warning

  # Keeps the other threads out of V8 while the process forks.
  module ForkHooks
    singleton_class.attr_accessor :timeout

    def _fork
      MiniRacer.pause(timeout: ForkHooks.timeout) { super }
    end
  end
  private_constant :ForkHooks

  def self.install_fork_hooks!(timeout: 5.0)
    unless respond_to?(:pause) && Process.respond_to?(:_fork)
      raise NotImplementedError,
            "MiniRacer fork hooks are not available on this platform"
    end
    unless timeout.nil? || (timeout.is_a?(Numeric) && timeout >= 0)
      raise ArgumentError, "timeout must be nil or a non-negative number"
    end
    unless Platform.__send__(:single_threaded?)
      log_warning(
        "mini_racer: fork hooks can't make contexts usable in a forked child " \
          "unless MiniRacer::Platform.set_flags!(:single_threaded) was called " \
          "before creating any Context or Snapshot"
      )
    end

    ForkHooks.timeout = timeout
    Process.singleton_class.prepend(ForkHooks)
    nil
  end

  class ScriptError < EvalError
    def initialize(message)
      message, *@frames = message.split("\n")
      @frames.map! { "JavaScript #{_1.strip}" }
      super(message)
    end

    def backtrace
      frames = super || []
      @frames + frames
    end
  end

  class SnapshotError < Error
    def initialize(message)
      message, *@frames = message.split("\n")
      @frames.map! { "JavaScript #{_1.strip}" }
      super(message)
    end

    def backtrace
      frames = super
      @frames + frames unless frames.nil?
    end
  end

  class Context
    LOAD_SUFFIX = "\n;void 0;".freeze
    autoload :SourceMaps, "mini_racer/source_maps"
    private_constant :LOAD_SUFFIX, :SourceMaps

    def load(filename)
      # Discard the completion value without serializing objects or invoking getters.
      source = File.read(filename) + LOAD_SUFFIX
      @source_maps ? eval(source, filename: File.path(filename)) : eval(source)
    end

    def write_heap_snapshot(file_or_io)
      f = nil
      implicit = false

      if String === file_or_io
        f = File.open(file_or_io, "w")
        implicit = true
      else
        f = file_or_io
      end

      raise ArgumentError, "file_or_io" unless File === f

      f.write(heap_snapshot())
    ensure
      f.close if implicit
    end
  end
end
