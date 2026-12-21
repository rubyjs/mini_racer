# frozen_string_literal: true

require "rubygems/package"
require_relative "engine"

module V8Build
  # Copy a closed list into a clean directory. Never glob the developer's lib/
  # for native files: it may contain unstripped binaries for a different ABI.
  def self.package(platform, stage, output = "pkg")
    engine = Engine.new(platform)
    stage = File.expand_path(stage)
    output = File.expand_path(output)
    engine.verify!(File.join(stage, "engine"))
    spec = Dir.chdir(ROOT) { Gem::Specification.load("mini_racer.gemspec").dup }
    spec.platform = Gem::Platform.new(platform)
    spec.extensions = []
    spec.require_paths = ["lib"]
    abis = MATRIX.fetch("ruby")
    spec.required_ruby_version = [">= #{abis.first}", "< #{abis.last.succ}.dev"]
    spec.required_rubygems_version = ">= 3.3.22" if platform.include?("-linux-")
    spec.files =
      spec.files.select do |f|
        f.start_with?("lib/") ||
          %w[README.md LICENSE.txt CHANGELOG CODE_OF_CONDUCT.md].include?(f)
      end
    suffix = platform.end_with?("-darwin") ? "bundle" : "so"
    artifacts = [
      "engine/#{engine.filename}",
      "engine/manifest.json",
      "engine/NOTICE.txt"
    ]
    artifacts.concat(abis.map { |abi| "#{abi}/mini_racer_extension.#{suffix}" })
    FileUtils.mkdir_p(output)
    Dir.mktmpdir("mini-racer-package-") do |tmp|
      Dir.chdir(tmp) do
        spec.files.each do |file|
          FileUtils.mkdir_p(File.dirname(file))
          FileUtils.cp(File.join(ROOT, file), file)
        end
        artifacts.each do |file|
          src = File.join(stage, file)
          unless File.file?(src) && File.size?(src) && !File.symlink?(src)
            raise "Invalid native artifact #{file}"
          end
          dest = File.join("lib/mini_racer", file)
          FileUtils.mkdir_p(File.dirname(dest))
          FileUtils.cp(src, dest)
          spec.files << dest
        end
        FileUtils.chmod(0o644, spec.files)
        file = File.join(output, spec.file_name)
        Gem::Package.build(spec, false, false, file)
        file
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  unless (2..3).cover?(ARGV.size)
    abort "Usage: #{$PROGRAM_NAME} PLATFORM STAGE_DIR [OUTPUT_DIR]"
  end
  V8Build.package(*ARGV)
end
