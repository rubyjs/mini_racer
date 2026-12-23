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
  require "json"
  engine_dir = File.join(__dir__, "mini_racer", "engine")
  manifest = File.join(engine_dir, "manifest.json")
  abi = RUBY_VERSION.split(".").first(2).join(".")
  unless File.file?(manifest)
    raise LoadError,
          "Missing mini_racer engine for #{RUBY_PLATFORM}, Ruby #{abi}. Reinstall the native gem or run bundle exec rake compile."
  end
  begin
    engine = JSON.parse(File.read(manifest))
    unless engine.is_a?(Hash) &&
             %w[id version].all? { |k|
               engine[k].is_a?(String) && !engine[k].empty?
             }
      raise LoadError, "Incomplete mini_racer engine manifest: #{manifest}"
    end
  rescue JSON::ParserError => e
    raise LoadError,
          "Invalid mini_racer engine manifest: #{manifest} (#{e.message})"
  end
  suffix = RUBY_PLATFORM.include?("darwin") ? "dylib" : "so"
  # A source build installs its extension in RubyGems' extension directory.
  # A native gem must never fall back to a different Ruby's adapter.
  if File.file?(File.join(__dir__, "..", "v8.lock"))
    require "mini_racer_extension"
  elsif File.directory?(File.join(__dir__, "mini_racer", abi))
    require_relative "mini_racer/#{abi}/mini_racer_extension"
  else
    raise LoadError,
          "No mini_racer adapter for Ruby #{abi} on #{RUBY_PLATFORM}. Update mini_racer and Bundler."
  end
  MiniRacer.__send__(
    :__load_engine,
    File.join(engine_dir, "libmini_racer_v8.#{suffix}"),
    engine.fetch("id"),
    engine.fetch("version")
  )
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
