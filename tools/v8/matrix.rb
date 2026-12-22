# frozen_string_literal: true

require "open3"
require_relative "engine"

# What to do for the version on main. Publishing needs locked engines, so if any
# are missing, build and lock those first.
def release_operation
  require_relative "../../lib/mini_racer/version"
  version = MiniRacer::VERSION
  tag = "refs/tags/v#{version}"
  out, status = Open3.capture2("git", "ls-remote", "origin", tag)
  abort "Can't look up #{tag}" unless status.success?
  return "verify" unless out.empty?
  changelog = File.read(File.join(V8Build::ROOT, "CHANGELOG"))
  unless changelog.match?(/^- #{Regexp.escape(version)} - \d/)
    abort "Add #{version} and its date to the CHANGELOG to release it"
  end
  locked =
    V8Build::MATRIX
      .fetch("platforms")
      .all? { |platform| V8Build::Engine.new(platform).locked }
  locked ? "publish" : "refresh-engines"
end

# Build once per platform; fan the same bytes out to OS/Ruby test jobs.
operation = ARGV.fetch(0, "verify")
operation = release_operation if operation == "release"
platforms = V8Build::MATRIX.fetch("platforms")
platforms = platforms.grep(/^x86_64-linux-/) if operation == "beta"
builds = []
tests = []
platforms.each do |platform|
  if platform.end_with?("darwin")
    arch = platform.start_with?("x86_64") ? "-intel" : ""
    runners = %w[macos-15 macos-26].map { |os| os + arch }
    builder = runners.first
  else
    builder = "ubuntu-24.04"
    runners = [platform.start_with?("aarch64") ? "ubuntu-24.04-arm" : builder]
  end
  engine = V8Build::Engine.new(platform)
  locked = !engine.locked.nil?
  if operation == "publish" && !locked
    abort "Missing trusted engine: #{platform}"
  end
  # Only verification runs may consume unpromoted, disposable cache entries.
  cache_key = ""
  if !locked && %w[verify beta].include?(operation)
    cache_key = "mini-racer-v8-#{platform}-#{engine.id}"
  end
  builds << {
    platform: platform,
    runner: builder,
    locked: locked,
    cache_key: cache_key
  }
  runners.product(V8Build::MATRIX.fetch("ruby")) do |runner, ruby|
    tests << { platform: platform, runner: runner, ruby: ruby }
  end
end
puts "operation=#{operation}"
puts "builds=#{JSON.generate(builds)}"
puts "tests=#{JSON.generate(tests)}"
