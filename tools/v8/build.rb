# frozen_string_literal: true

require_relative "engine"
require "etc"
require "open3"

module V8Build
  # Deliberately separate from extconf: a gem install must never bootstrap GN.
  class Builder
    XCODE = "26.3"
    DEPOT_REV = "9c3cbc719d934c8f248ad21103c06abf6997404f"
    DEPOT = File.join(WORK, "depot_tools")
    V8 = File.join(WORK, "v8")
    GN = File.join(__dir__, "gn")
    TARGET = "custom_deps/mini_racer_v8"

    def initialize(engine)
      @engine = engine
      @platform = engine.platform
      @cpu = @platform.start_with?("x86_64-") ? "x64" : "arm64"
      @out = "out/mini_racer-#{@platform}"
    end

    def run
      if @platform.include?("darwin") != RUBY_PLATFORM.include?("darwin")
        abort "Expected a #{@platform} build host or a compatible cross-builder"
      end
      if @platform.end_with?("-darwin")
        if ENV["GITHUB_ACTIONS"] == "true"
          ENV[
            "DEVELOPER_DIR"
          ] = "/Applications/Xcode_#{XCODE}.app/Contents/Developer"
        end
        @xcode = capture("xcodebuild", "-version")
        unless @xcode.lines.first.strip == "Xcode #{XCODE}"
          abort "Expected Xcode #{XCODE}, got #{@xcode}"
        end
      end
      if @platform.end_with?("-musl")
        root =
          ENV.fetch("MINI_RACER_MUSL_SYSROOT") do
            abort "Run tools/v8/musl/sysroot first and set MINI_RACER_MUSL_SYSROOT"
          end
        @sysroot = File.expand_path(root)
      end
      FileUtils.mkdir_p(WORK)
      ENV["DEPOT_TOOLS_UPDATE"] = "0"
      ENV["DEPOT_TOOLS_METRICS"] = "0"
      ENV["PATH"] = [DEPOT, ENV.fetch("PATH")].join(File::PATH_SEPARATOR)
      Dir.chdir(WORK) { sync }
      Dir.chdir(V8) do
        args = configure
        build
        stage(args)
      end
    end

    private

    def capture(*cmd)
      stdout, status = Open3.capture2(*cmd)
      raise "Failed: #{cmd.join(" ")}" unless status.success?
      stdout.strip
    end

    def sync_depot_tools
      unless File.directory?(File.join(DEPOT, ".git"))
        system("git", "init", "--quiet", DEPOT, exception: true)
      end
      unless system(
               "git",
               "-C",
               DEPOT,
               "cat-file",
               "-e",
               DEPOT_REV,
               err: File::NULL
             )
        system(
          "git",
          "-C",
          DEPOT,
          "fetch",
          "--depth=1",
          "https://chromium.googlesource.com/chromium/tools/depot_tools.git",
          DEPOT_REV,
          exception: true
        )
      end
      system(
        "git",
        "-C",
        DEPOT,
        "checkout",
        "--quiet",
        "--detach",
        DEPOT_REV,
        exception: true
      )
      # DEPOT_TOOLS_UPDATE=0 also skips gclient's normal Python bootstrap.
      # Initialize the pinned checkout without pulling a newer depot_tools.
      system(
        { "DEPOT_TOOLS_DIR" => DEPOT },
        File.join(DEPOT, "ensure_bootstrap"),
        exception: true
      )
      # ensure_bootstrap can exit successfully even if its Python install failed.
      system(
        File.join(DEPOT, "python-bin/python3"),
        "--version",
        exception: true
      )
    end

    def sync
      sync_depot_tools
      revision = PIN.fetch("commit")
      raise "Invalid V8 commit" unless /\A[0-9a-f]{40}\z/.match?(revision)
      File.write(".gclient", <<~PYTHON)
        solutions = [{
          'name': 'v8', 'url': 'https://chromium.googlesource.com/v8/v8.git',
          'managed': True,
          'custom_deps': {'v8/test/test262/data': None, 'v8/test/mozilla/data': None, 'v8/test/benchmarks/data': None},
        }]
      PYTHON
      system(
        "gclient",
        "sync",
        "--no-history",
        "--revision",
        "v8@#{revision}",
        exception: true
      )
      unless capture("git", "-C", V8, "rev-parse", "HEAD") == revision
        raise "Unexpected V8 checkout"
      end
      header = File.read(File.join(V8, "include/v8-version.h"))
      components =
        %w[MAJOR_VERSION MINOR_VERSION BUILD_NUMBER PATCH_LEVEL].map do |name|
          header[/^#define V8_#{name} +([0-9]+)$/, 1]
        end
      components.pop if components.last == "0"
      unless components.join(".") == PIN.fetch("version") &&
               header.match?(/^#define V8_IS_CANDIDATE_VERSION +0$/)
        raise "Unexpected V8 version"
      end
    end

    def configure
      FileUtils.mkdir_p(TARGET)
      FileUtils.cp(Dir[File.join(GN, "{BUILD.gn,exports.map}")], TARGET)
      FileUtils.cp(
        Dir[File.join(ROOT, "ext/mini_racer_extension/*.{cc,h}")],
        TARGET
      )
      File.write(File.join(TARGET, "engine_id"), @engine.id)
      args = File.read(File.join(GN, "args.gn"))
      args << "target_cpu = \"#{@cpu}\"\nv8_target_cpu = \"#{@cpu}\"\n"
      # Such as ccache. The engine ID doesn't cover it, so it must not change
      # what the compiler writes.
      wrapper = ENV["V8_CC_WRAPPER"]
      args << "cc_wrapper = \"#{wrapper}\"\n" if wrapper
      if @platform.end_with?("-darwin")
        args << "mac_deployment_target = \"13.0\"\n"
      else
        # Generators as well as the target need a sysroot on cross builds.
        (%w[amd64] + (@cpu == "arm64" ? %w[arm64] : [])).each do |arch|
          system(
            "python3",
            "build/linux/sysroot_scripts/install-sysroot.py",
            "--arch=#{arch}",
            exception: true
          )
        end
        args << "use_sysroot = true\n"
        if @platform.end_with?("-musl")
          args << capture(
            RbConfig.ruby,
            File.join(__dir__, "musl/prepare.rb"),
            V8,
            @cpu,
            @sysroot
          ) << "\n"
        end
      end
      FileUtils.mkdir_p(@out)
      File.write(File.join(@out, "args.gn"), args)
      system("gn", "gen", @out, "--fail-on-unused-args", exception: true)
      args
    end

    def build
      parallelism = Integer(ENV.fetch("V8_JOBS") { Etc.nprocessors })
      raise "V8_JOBS must be positive" unless parallelism.positive?
      system(
        "autoninja",
        "-C",
        @out,
        "-j",
        parallelism.to_s,
        TARGET,
        exception: true
      )
    end

    def stage(args)
      directory = @engine.output
      FileUtils.mkdir_p(directory)
      binary = File.join(directory, @engine.filename)
      # Replace the inode, not the bytes of any engine already mapped by Ruby.
      FileUtils.rm_f(binary)
      FileUtils.cp(File.join(@out, @engine.filename), binary)
      if @platform.end_with?("-darwin")
        system("strip", "-x", binary, exception: true)
        system("codesign", "--force", "--sign", "-", binary, exception: true)
      else
        system(
          "third_party/llvm-build/Release+Asserts/bin/llvm-strip",
          "--strip-unneeded",
          binary,
          exception: true
        )
      end
      notice = File.join(directory, "NOTICE.txt")
      notices(notice)
      manifest =
        @engine.metadata.merge(
          "sha256" => Digest::SHA256.file(binary).hexdigest,
          "notice_sha256" => Digest::SHA256.file(notice).hexdigest,
          "depot_tools" => DEPOT_REV,
          "xcode" => @xcode,
          "deps_sha256" => Digest::SHA256.file("DEPS").hexdigest,
          "gn_args" =>
            args
              .lines
              .map(&:strip)
              .reject { |line| line.start_with?("#") }
              .map do |line|
                @sysroot ? line.gsub(@sysroot, "<musl-sysroot>") : line
              end,
          "clang" =>
            capture(
              "third_party/llvm-build/Release+Asserts/bin/clang",
              "--version"
            ).lines.first.strip
        )
      File.write(
        File.join(directory, "manifest.json"),
        JSON.pretty_generate(manifest) + "\n"
      )
      @engine.verify!(directory)
      puts "Built V8 #{PIN.fetch("version")} in #{directory}"
    end

    def notices(path)
      patterns = %w[
        LICENSE*
        third_party/*/{LICENSE*,COPYING*}
        third_party/*/src/{LICENSE*,COPYING*}
        third_party/rust/chromium_crates_io/vendor/*/{LICENSE*,COPYING*}
      ]
      files = Dir.glob(patterns).select { |file| File.file?(file) }.sort.uniq
      %w[LICENSE third_party/icu/ third_party/libc++/].each do |prefix|
        unless files.any? { |file| file.start_with?(prefix) }
          raise "Missing license: #{prefix}"
        end
      end
      File.open(path, "wb") do |io|
        files.each do |file|
          io << "\n===== V8: #{file} =====\n\n"
          IO.copy_stream(file, io)
        end
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  engine = V8Build::Engine.new(ARGV.fetch(0) { V8Build::Engine.local_platform })
  V8Build::Builder.new(engine).run
end
