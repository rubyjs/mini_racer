# frozen_string_literal: true

require "test_helper"
require "open3"
require "rbconfig"

class EngineLoaderTest < Minitest::Test
  def test_handshake_rejects_a_mismatched_engine_before_initialization
    skip "No V8 engine on TruffleRuby" unless RUBY_ENGINE == "ruby"
    adapter =
      $LOADED_FEATURES.find do |path|
        path.match?(%r{/mini_racer_extension\.(so|bundle)$})
      end
    entry = $LOADED_FEATURES.find { |path| path.end_with?("/mini_racer.rb") }
    engine =
      Dir[
        File.join(File.dirname(entry), "mini_racer/engine/libmini_racer_v8.*")
      ].fetch(0)
    script = <<~'RUBY'
      require ARGV.fetch(0)
      path, id, version = ARGV.drop(1)
      def rejected(path, id, version, expected = LoadError)
        MiniRacer.send(:__load_engine, path, id, version)
        abort "unexpectedly accepted engine"
      rescue expected => error
        puts error.message
      end
      [-> { MiniRacer::Context.new }, -> { MiniRacer::Snapshot.new },
       -> { MiniRacer::Snapshot.load("") }].each do |operation|
        operation.call
        abort "accessed V8 before loading the engine"
      rescue MiniRacer::Error => error
        raise unless error.message.include?("engine is not loaded")
      end
      rejected(File.basename(path), id, version, ArgumentError)
      rejected("#{path}.missing", id, version)
      rejected(path, "wrong-id", version)
      rejected(path, id, "wrong-version")
      abort if defined?(MiniRacer::V8_VERSION)
      MiniRacer.send(:__load_engine, path, id, version)
      rejected(path, id, version)
      MiniRacer::Platform.set_flags!(:single_threaded, :expose_gc)
      context = MiniRacer::Context.new
      abort unless context.eval("typeof gc") == "function"
      abort unless context.eval("6 * 7") == 42
      context.dispose
    RUBY
    out, err, status =
      Open3.capture3(
        RbConfig.ruby,
        "-e",
        script,
        adapter,
        engine,
        MiniRacer::V8_BUILD_ID,
        MiniRacer::V8_VERSION
      )
    assert status.success?, err
    assert_match(/path must be absolute/, out)
    assert_match(/Failed to load MiniRacer V8 engine/, out)
    assert_match(/build ID mismatch/, out)
    assert_match(/version mismatch/, out)
    assert_match(/already loaded/, out)
    assert MiniRacer::V8_VERSION.frozen?
    assert MiniRacer::V8_BUILD_ID.frozen?
    refute MiniRacer.respond_to?(:__load_engine)
  end
end
