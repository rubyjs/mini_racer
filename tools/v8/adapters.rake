# frozen_string_literal: true

# Separate, dependency-free Rake entry point for rake-compiler-dock images.
require "json"
require "rake/extensiontask"

matrix = JSON.parse(File.read("tools/v8/platforms.json"))
platform = ENV.fetch("RCD_PLATFORM")
abort "Unknown platform" unless matrix.fetch("platforms").include?(platform)
versions = ENV.fetch("RUBY_CC_VERSION").split(":")
ENV["RUBY_CC_VERSION"] = matrix
  .fetch("ruby")
  .map do |abi|
    versions.find { |version| version.start_with?("#{abi}.") } ||
      abort("Missing Ruby #{abi} cross toolchain")
  end
  .join(":")
Rake::ExtensionTask.new("mini_racer_extension") do |ext|
  ext.cross_compile = true
  ext.cross_platform = platform
  ext.cross_config_options << "--enable-adapter-only"
  ext.lib_dir = "lib/mini_racer"
  ext.source_pattern = "*.{c,h}"
end
