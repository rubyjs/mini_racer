# frozen_string_literal: true

require "minitest/autorun"
require "minitest/mock"
require "open-uri"
require "open3"
require "stringio"
require_relative "../package"

class PackagingTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("mini-racer-build-test-")
    @engine = V8Build::Engine.new("x86_64-linux-gnu")
    @source = File.join(@dir, "engine")
    FileUtils.mkdir_p(@source)
    @manifest =
      @engine.metadata.merge(
        "sha256" => Digest::SHA256.hexdigest("library"),
        "notice_sha256" => Digest::SHA256.hexdigest("license")
      )
    File.write(File.join(@source, "manifest.json"), JSON.generate(@manifest))
    File.write(File.join(@source, @engine.filename), "library")
    File.write(File.join(@source, "NOTICE.txt"), "license")
    V8Build::MATRIX
      .fetch("ruby")
      .each do |abi|
        FileUtils.mkdir_p(File.join(@dir, abi))
        File.write(File.join(@dir, abi, "mini_racer_extension.so"), abi)
      end
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def test_only_one_engine_and_one_adapter_per_abi
    File.write(File.join(@source, "large.a"), "unwanted")
    path = nil
    capture_io { path = V8Build.package(@engine.platform, @dir, @dir) }
    gem = Gem::Package.new(path)
    spec = gem.spec
    assert_equal @engine.platform, spec.platform.to_s
    assert_empty spec.extensions
    assert_empty spec.runtime_dependencies
    assert_equal ["lib"], spec.require_paths
    assert_empty gem.contents.grep(%r{^(?:ext|tools)/|\.a$|\.lock$})
    assert_equal ["lib/mini_racer/engine/#{@engine.filename}"],
                 gem.contents.grep(/libmini_racer_v8/)
    abis = V8Build::MATRIX.fetch("ruby")
    assert_equal abis.size,
                 gem.contents.grep(%r{/mini_racer_extension.so$}).size
    abis.each do |abi|
      assert_includes gem.contents,
                      "lib/mini_racer/#{abi}/mini_racer_extension.so"
      assert spec.required_ruby_version.satisfied_by?(Gem::Version.new(abi))
    end
    refute spec.required_ruby_version.satisfied_by?(
             Gem::Version.new(abis.last.succ)
           )
  end

  def test_darwin_uses_bundles_and_one_dylib
    engine = V8Build::Engine.new("arm64-darwin")
    File.rename(
      File.join(@source, @engine.filename),
      File.join(@source, engine.filename)
    )
    File.write(
      File.join(@source, "manifest.json"),
      JSON.generate(@manifest.merge(engine.metadata))
    )
    Dir[File.join(@dir, "*/mini_racer_extension.so")].each do |file|
      File.rename(file, file.sub(/\.so$/, ".bundle"))
    end
    path = nil
    capture_io { path = V8Build.package(engine.platform, @dir, @dir) }
    gem = Gem::Package.new(path)
    assert_equal engine.platform, gem.spec.platform.to_s
    assert_empty gem.contents.grep(/\.so$/)
    assert_equal 1, gem.contents.grep(/\.dylib$/).length
    assert_equal V8Build::MATRIX.fetch("ruby").length,
                 gem.contents.grep(/\.bundle$/).length
  end

  def test_missing_abi_and_wrong_platform_are_rejected
    FileUtils.remove_entry(File.join(@dir, V8Build::MATRIX.fetch("ruby").first))
    assert_raises(RuntimeError) do
      V8Build.package(@engine.platform, @dir, @dir)
    end
    assert_raises(RuntimeError) do
      V8Build.package("x86_64-linux-musl", @dir, @dir)
    end
    assert_raises(ArgumentError) { V8Build::Engine.new("x86_64-linux") }
  end

  def test_lock_is_independent_of_downloaded_files
    @engine.verify!(@source, expected: @manifest)
    File.write(File.join(@source, @engine.filename), "wrong")
    assert_raises(RuntimeError) { @engine.verify!(@source) }
    forged = @manifest.merge("sha256" => Digest::SHA256.hexdigest("wrong"))
    File.write(File.join(@source, "manifest.json"), JSON.generate(forged))
    assert_raises(RuntimeError) do
      @engine.verify!(@source, expected: @manifest)
    end
  end

  def test_platform_resolution_distinguishes_libc_and_darwin_releases
    {
      "x86_64-linux" => "x86_64-linux-gnu",
      "aarch64-linux-musl" => "aarch64-linux-musl",
      "arm64-darwin25" => "arm64-darwin"
    }.each do |local, expected|
      Gem::Platform.stub(:local, Gem::Platform.new(local)) do
        assert_equal expected, V8Build::Engine.local_platform
      end
    end
  end

  def test_source_download_is_explicit_verified_and_cached
    destination = File.join(@dir, "dest")
    saved = ENV.delete("MINI_RACER_ENGINE_DIR")
    requests = []
    download =
      lambda do |url, *_args, &block|
        requests << url
        block.call(
          StringIO.new(File.binread(File.join(@source, File.basename(url))))
        )
      end
    @engine.stub(:output, File.join(@dir, "empty")) do
      @engine.stub(:locked, @manifest) do
        URI.stub(:open, download) do
          assert_raises(RuntimeError) { @engine.prepare(destination) }
          assert_empty requests
          2.times { @engine.prepare(destination, download: true) }
          assert_equal 2, requests.size
          assert_equal @manifest, @engine.verify!(destination)
          File.write(File.join(destination, @engine.filename), "modified")
          assert_raises(RuntimeError) do
            @engine.prepare(destination, download: true)
          end
        end
      end
    end
  ensure
    ENV["MINI_RACER_ENGINE_DIR"] = saved
  end

  def test_setup_builds_v8_only_on_explicit_request
    # Record the commands without installing gems or starting the upstream build.
    bundle = File.join(@dir, "bundle")
    File.write(bundle, <<~'SH')
      #!/bin/sh
      echo "$*|${MINI_RACER_ENGINE_DIR-}"
    SH
    File.chmod(0o755, bundle)
    env = {
      "PATH" => "#{@dir}:#{ENV.fetch("PATH")}",
      "MINI_RACER_ENGINE_DIR" => nil
    }
    setup = File.join(V8Build::ROOT, "bin/setup")
    out, err, status = Open3.capture3(env, setup)
    assert status.success?, err
    assert_equal ["install|", "exec rake compile|"], out.lines(chomp: true)

    out, err, status =
      Open3.capture3(env, setup, "--engine", "engine", chdir: @dir)
    assert status.success?, err
    assert_equal "exec rake v8:import compile|#{File.realpath(@source)}",
                 out.lines.last.chomp

    env["MINI_RACER_ENGINE_DIR"] = @source
    out, err, status = Open3.capture3(env, setup, "--build-v8")
    assert status.success?, err
    assert_equal "exec rake v8:build compile|", out.lines.last.chomp
    out, _, status = Open3.capture3(env, setup, "--engine")
    assert_equal 2, status.exitstatus
    assert_empty out
  end

  def test_checkout_without_an_engine_points_to_the_v8_build_task
    prepare = <<~'RUBY'
      require "rake"
      Rake.application.init("rake", ["--silent"])
      Rake.application.load_rakefile
      V8Build::Engine.class_eval do
        def output = File.join(ENV.fetch("EMPTY"), "cache")
        def locked = nil
      end
      Rake::Task["v8:prepare"].invoke
    RUBY
    run = ->(override) do
      Open3.capture3(
        { "EMPTY" => @dir, "MINI_RACER_ENGINE_DIR" => override },
        RbConfig.ruby,
        "-e",
        prepare,
        chdir: V8Build::ROOT
      )
    end

    _, err, status = run.call(nil)
    refute status.success?
    assert_match(/\ANo matching mini_racer engine/, err)
    assert_includes err, "bundle exec rake v8:build compile"
    refute_includes err, "force_ruby_platform"

    # Building V8 can't fix a bad override.
    File.write(File.join(@source, "manifest.json"), "{}")
    _, err, status = run.call(@source)
    refute status.success?
    assert_includes err, "unset MINI_RACER_ENGINE_DIR=#{@source}"
    refute_includes err, "rake v8:build compile"
  end

  def test_imported_engine_is_verified_and_reusable_without_an_override
    saved = ENV["MINI_RACER_ENGINE_DIR"]
    @engine.stub(:output, File.join(@dir, "cache")) do
      ENV["MINI_RACER_ENGINE_DIR"] = @source
      @engine.prepare(@engine.output)
      File.write(File.join(@source, @engine.filename), "corrupted")
      assert_raises(RuntimeError) { @engine.prepare(@engine.output) }
      ENV.delete("MINI_RACER_ENGINE_DIR")
      assert_equal @manifest, @engine.prepare(File.join(@dir, "dest"))
    end
  ensure
    ENV["MINI_RACER_ENGINE_DIR"] = saved
  end

  def test_source_gem_includes_the_recipe_but_no_binaries
    spec = Gem::Specification.load("mini_racer.gemspec")
    assert_empty spec.runtime_dependencies
    assert_equal ["ext/mini_racer_extension/extconf.rb"], spec.extensions
    assert_empty spec.files.grep(/\.(?:so|dylib|bundle|o|a)$/)
    %w[
      v8.lock
      engines.lock
      tools/v8/gn/BUILD.gn
      tools/v8/build.rb
      tools/v8/musl/patches/build.patch
      tools/v8/musl/sysroot
      ext/mini_racer_extension/mini_racer_engine.cc
    ].each { |path| assert_includes spec.files, path }
  end
end
