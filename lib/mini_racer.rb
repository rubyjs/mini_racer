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
  end
  class ParseError < EvalError
  end
  class ScriptTerminatedError < EvalError
  end
  class V8OutOfMemoryError < EvalError
  end

  class RuntimeError < EvalError
    def initialize(message, stack = "")
      @frames = stack.split("\n").map { "JavaScript #{_1.strip}" }
      super(message)
    end

    def backtrace
      frames = super
      @frames + frames unless frames.nil?
    end
  end

  module ForkHooks
    def _fork
      paused = false
      MiniRacer.pause(timeout: MiniRacer.fork_hook_timeout)
      paused = true

      super
    ensure
      exception = $!
      if paused
        begin
          MiniRacer.resume
        rescue StandardError
          # Keep the original fork/pause failure.
          raise unless exception
        end
      end
    end
  end
  private_constant :ForkHooks

  @fork_hook_timeout = 5.0
  @fork_hooks_installed = false
  MAX_FORK_HOOK_TIMEOUT = 10 * 365 * 24 * 60 * 60
  private_constant :MAX_FORK_HOOK_TIMEOUT

  class << self
    attr_reader :fork_hook_timeout

    def install_fork_hooks!(timeout: 5.0)
      unless respond_to?(:pause) && respond_to?(:resume)
        raise NotImplementedError,
              "MiniRacer.pause/resume fork coordination is not available on this platform"
      end
      unless Process.respond_to?(:_fork, true)
        raise NotImplementedError,
              "Process._fork is not available on this platform"
      end
      unless timeout.nil?
        unless timeout.is_a?(Numeric)
          raise ArgumentError,
                "timeout must be nil or a finite number between 0 and 10 years"
        end
        timeout = timeout.to_f
        unless timeout.finite? && timeout >= 0 &&
                 timeout <= MAX_FORK_HOOK_TIMEOUT
          raise ArgumentError,
                "timeout must be nil or a finite number between 0 and 10 years"
        end
      end

      warn_about_default_fork_platform
      @fork_hook_timeout = timeout
      unless @fork_hooks_installed
        Process.singleton_class.prepend(ForkHooks)
        @fork_hooks_installed = true
      end
      true
    end

    private

    def warn_about_default_fork_platform
      return unless Platform.respond_to?(:_fork_safety_status, true)

      status = Platform.__send__(:_fork_safety_status)
      return if status == :single_threaded
      return if @fork_hook_warning_pid == Process.pid

      detail =
        case status
        when :default_initialized
          "V8's default platform is already initialized in this process. "
        when :inherited_initialization
          "The process inherited V8 initialization that was in progress at fork. "
        else
          "The default V8 platform is currently configured. "
        end
      warn "mini_racer: #{detail}" \
             "Fork hooks only quiesce MiniRacer operations; they cannot make an " \
             "initialized default V8 worker pool usable in a child. If forked " \
             "children use MiniRacer, configure " \
             "MiniRacer::Platform.set_flags!(:single_threaded) before creating " \
             "any Context or Snapshot."
      @fork_hook_warning_pid = Process.pid
    end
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
    def load(filename)
      # Discard the completion value without serializing objects or invoking getters.
      eval(File.read(filename) + "\n;void 0;")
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
