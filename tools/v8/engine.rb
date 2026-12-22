# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "tmpdir"
require "tempfile"

# Used by development builds and source gems only. The native gem never fetches
# an engine, and contains neither the toolchain nor this code.
module V8Build
  ROOT = File.expand_path("../..", __dir__)
  WORK = File.join(ROOT, ".v8-build")
  PIN = JSON.parse(File.read(File.join(ROOT, "v8.lock"))).freeze
  MATRIX = JSON.parse(File.read(File.join(__dir__, "platforms.json"))).freeze
  LOCK = File.join(ROOT, "engines.lock")
  RELEASES = "https://github.com/rubyjs/mini_racer/releases/download"

  class Engine
    attr_reader :platform, :id

    def self.local_platform
      local = Gem::Platform.local
      platform =
        case local.os
        when "darwin"
          "#{local.cpu}-darwin"
        when "linux"
          "#{local.cpu}-linux-#{local.version || "gnu"}"
        end
      unless MATRIX.fetch("platforms").include?(platform)
        raise "Unsupported engine platform: #{local}. Supported: #{MATRIX.fetch("platforms").join(", ")}."
      end
      platform
    end

    def initialize(platform = Engine.local_platform)
      unless MATRIX.fetch("platforms").include?(platform)
        raise ArgumentError, "Unknown platform: #{platform}"
      end
      @platform = platform
      @id = build_id
    end

    def filename
      "libmini_racer_v8.#{platform.end_with?("-darwin") ? "dylib" : "so"}"
    end

    def output
      File.join(WORK, "engines", platform)
    end

    def metadata
      PIN.merge("id" => id, "platform" => platform)
    end

    def locked
      record = JSON.parse(File.read(LOCK))[platform]
      record if record && metadata.all? { |k, v| record[k] == v }
    end

    def verify!(directory, expected: nil)
      record = JSON.parse(File.read(File.join(directory, "manifest.json")))
      unless metadata.all? { |k, v| record[k] == v } &&
               (!expected || expected == record)
        raise "Wrong or stale #{platform} engine (expected #{id}); run rake v8:build"
      end
      {
        filename => "sha256",
        "NOTICE.txt" => "notice_sha256"
      }.each do |file, field|
        unless Digest::SHA256.file(File.join(directory, file)).hexdigest ==
                 record.fetch(field)
          raise "Invalid checksum for #{platform} #{file}"
        end
      end
      record
    end

    def prepare(destination, download: false)
      local = ENV["MINI_RACER_ENGINE_DIR"]
      return install(File.expand_path(local), destination) if local
      if File.file?(File.join(output, "manifest.json"))
        if JSON.parse(File.read(File.join(output, "manifest.json")))["id"] == id
          return install(output, destination)
        end
      end
      return fetch(destination) if download && locked
      raise <<~ERROR
        No matching mini_racer engine for #{platform} (V8 #{PIN.fetch("version")}).
        Prefer the native gem: update Bundler, check lockfile platforms and disable force_ruby_platform.
        For a source install set MINI_RACER_ENGINE_DIR to your local engine directory or
        MINI_RACER_DOWNLOAD_ENGINE=1 to use a pinned release, if available.
        To build this revision from source run: ruby tools/v8/build.rb #{platform}
      ERROR
    end

    def fetch(directory)
      record = locked
      raise "No published engine locked for #{platform} #{id}" unless record
      require "open-uri"
      manifest = File.join(directory, "manifest.json")
      if File.file?(manifest) && JSON.parse(File.read(manifest)) == record
        return verify!(directory, expected: record)
      end
      Dir.mktmpdir("mini-racer-engine-") do |tmp|
        [filename, "NOTICE.txt"].each do |name|
          URI.open(
            "#{RELEASES}/engine-#{id}/#{name}",
            "rb",
            open_timeout: 20,
            read_timeout: 120
          ) { |io| IO.copy_stream(io, File.join(tmp, name)) }
        end
        File.write(
          File.join(tmp, "manifest.json"),
          JSON.pretty_generate(record) + "\n"
        )
        install(tmp, directory, expected: record)
      end
    end

    private

    def install(source, destination, expected: nil)
      record = verify!(source, expected: expected)
      return record if File.expand_path(source) == File.expand_path(destination)
      FileUtils.mkdir_p(destination)
      [filename, "NOTICE.txt", "manifest.json"].each do |name|
        src = File.join(source, name)
        dest = File.join(destination, name)
        next if File.file?(dest) && FileUtils.compare_file(src, dest)
        # Never truncate a mapped engine in a running development process.
        Tempfile.create(name, destination) do |f|
          IO.copy_stream(src, f)
          f.close
          File.chmod(0o644, f.path)
          File.rename(f.path, dest)
        end
      end
      verify!(destination, expected: record)
    end

    # Includes the V8 DEPS revision via PIN, but not the gem/Ruby version,
    # generated outputs or the Ruby-specific side of the adapter.
    def build_id
      inputs = %w[
        v8.lock
        tools/v8/build.rb
        tools/v8/engine.rb
        tools/v8/gn/*
        ext/mini_racer_extension/*.{cc,h}
      ]
      inputs << "tools/v8/musl/**/*" if platform.end_with?("-musl")
      hash = Digest::SHA256.new << platform
      Dir
        .glob(inputs, base: ROOT)
        .sort
        .each do |relative|
          path = File.join(ROOT, relative)
          next unless File.file?(path)
          hash << "\0" << relative << "\0" << Digest::SHA256.file(path).digest
        end
      hash.hexdigest
    end
  end
end
