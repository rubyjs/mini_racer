# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require_relative "../engine"

class V8MatrixTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("mini-racer-matrix-")
    FileUtils.mkdir_p(File.join(@dir, "tools"))
    FileUtils.cp_r(File.expand_path("..", __dir__), File.join(@dir, "tools/v8"))
    extension = "ext/mini_racer_extension"
    FileUtils.mkdir_p(File.join(@dir, extension))
    FileUtils.cp(
      Dir[File.join(V8Build::ROOT, extension, "*.{cc,h}")],
      File.join(@dir, extension)
    )
    FileUtils.cp(File.join(V8Build::ROOT, "v8.lock"), @dir)
    File.write(File.join(@dir, "engines.lock"), "{}")
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def matrix(operation)
    out, err, status =
      Open3.capture3(
        RbConfig.ruby,
        "tools/v8/matrix.rb",
        operation,
        chdir: @dir
      )
    assert status.success?, err
    out.lines.to_h do |line|
      name, json = line.split("=", 2)
      [name, JSON.parse(json)]
    end
  end

  def keys
    matrix("verify")
      .fetch("builds")
      .to_h { |b| b.values_at("platform", "cache_key") }
  end

  def test_verification_reuses_engines_until_engine_inputs_change
    original = keys
    assert_equal V8Build::MATRIX.fetch("platforms").sort, original.keys.sort
    assert_equal original.size, original.values.uniq.size
    refute_includes original.values, ""
    File.write(
      File.join(@dir, "ext/mini_racer_extension/mini_racer_extension.c"),
      "adapter"
    )
    File.write(File.join(@dir, "mini_racer.gemspec"), "new gem version")
    assert_equal original, keys

    File.write(File.join(@dir, "tools/v8/musl/overlay"), "new patch")
    changed = keys
    invalidated = original.keys.select { |p| original[p] != changed[p] }
    assert_equal original.keys.grep(/-musl$/), invalidated
    File.write(
      File.join(@dir, "ext/mini_racer_extension/mini_racer_v8.cc"),
      "new bridge"
    )
    bridge = keys
    assert_empty changed.values & bridge.values
    pin = V8Build::PIN.merge("commit" => "1" * 40)
    File.write(File.join(@dir, "v8.lock"), JSON.pretty_generate(pin) + "\n")
    assert_empty bridge.values & keys.values
  end

  def test_only_verification_can_use_unlocked_cache_entries
    %w[extended refresh-engines].each do |operation|
      matrix(operation)
        .fetch("builds")
        .each do |build|
          refute build.fetch("locked")
          assert_empty build.fetch("cache_key")
        end
    end
    _, err, status =
      Open3.capture3(
        RbConfig.ruby,
        "tools/v8/matrix.rb",
        "publish",
        chdir: @dir
      )
    refute status.success?
    assert_includes err, "Missing trusted engine"

    lock =
      V8Build::MATRIX
        .fetch("platforms")
        .to_h { |platform| [platform, V8Build::Engine.new(platform).metadata] }
    File.write(File.join(@dir, "engines.lock"), JSON.generate(lock))
    %w[verify beta extended refresh-engines publish].each do |operation|
      matrix(operation)
        .fetch("builds")
        .each do |build|
          assert build.fetch("locked")
          assert_empty build.fetch("cache_key")
        end
    end
  end
end
