# frozen_string_literal: true

require "minitest/autorun"
require "minitest/mock"
require "open3"
require_relative "../build"

class BuildTest < Minitest::Test
  def test_pinned_checkout_bootstraps_python_before_sync
    builder = V8Build::Builder.new(V8Build::Engine.new("x86_64-linux-gnu"))
    depot = V8Build::Builder::DEPOT
    commands = []
    builder.stub(:system, ->(*args, **) { commands << args }) do
      builder.send(:sync_depot_tools)
    end
    checkout, bootstrap, check = commands.last(3)
    assert_includes checkout, "checkout"
    assert_equal V8Build::Builder::DEPOT_REV, checkout.last
    assert_equal [
                   { "DEPOT_TOOLS_DIR" => depot },
                   File.join(depot, "ensure_bootstrap")
                 ],
                 bootstrap
    assert_equal [File.join(depot, "python-bin/python3"), "--version"], check
  end

  def test_musl_sysroot_uses_the_target_architecture_signing_keys
    # Run the container command with a recording apk, without Docker or downloads.
    probe = <<~'SH'
      docker() {
        while [ "$1" != "-ec" ]; do shift; done
        script=$2
        shift 2
        stubs='
          mkdir() { :; }
          cp() { :; }
          ln() { :; }
          apk() { echo "$@"; }
        '
        sh -ec "$stubs$script" "$@"
      }
      . ./tools/v8/musl/sysroot
    SH
    %w[aarch64 x86_64].each do |arch|
      out, err, status =
        Open3.capture3("sh", "-c", probe, "sysroot", "#{arch}-linux-musl", ".")
      assert status.success?, err
      assert_includes out, "--arch #{arch} "
      assert_includes out, "--keys-dir /usr/share/apk/keys/#{arch} "
      refute_includes out, "--allow-untrusted"
    end
  end

  def test_build_uses_available_processors_unless_overridden
    saved = ENV.delete("V8_JOBS")
    builder = V8Build::Builder.new(V8Build::Engine.new("x86_64-linux-gnu"))
    commands = []
    builder.stub(:system, ->(*args, **) { commands << args }) do
      Etc.stub(:nprocessors, 12) { builder.send(:build) }
      ENV["V8_JOBS"] = "2"
      builder.send(:build)
      ENV["V8_JOBS"] = "0"
      assert_raises(RuntimeError) { builder.send(:build) }
    end
    jobs = commands.map { |args| args.fetch(args.index("-j") + 1) }
    assert_equal %w[12 2], jobs
  ensure
    ENV["V8_JOBS"] = saved
  end

  def test_compiler_wrapper_is_opt_in
    saved = ENV.delete("V8_CC_WRAPPER")
    builder = V8Build::Builder.new(V8Build::Engine.new("x86_64-linux-gnu"))
    configure = -> do
      Dir.mktmpdir do |dir|
        Dir.chdir(dir) do
          builder.stub(:system, true) { builder.send(:configure) }
          File.read("out/mini_racer-x86_64-linux-gnu/args.gn")
        end
      end
    end
    refute_includes configure.call, "cc_wrapper"
    ENV["V8_CC_WRAPPER"] = "ccache"
    assert_includes configure.call, %(\ncc_wrapper = "ccache"\n)
  ensure
    ENV["V8_CC_WRAPPER"] = saved
  end
end
