# frozen_string_literal: true

require_relative "engine"

# Always regenerate from a complete set of the current build's artifacts.
# Only reviewed, trusted builds may write the result back to the repository.
root = ARGV.fetch(0)
lock =
  V8Build::MATRIX
    .fetch("platforms")
    .to_h do |platform|
      engine = V8Build::Engine.new(platform)
      [
        platform,
        engine.verify!(
          File.join(root, "engine-#{platform}"),
          expected: engine.locked
        )
      ]
    end
File.write(V8Build::LOCK, JSON.pretty_generate(lock) + "\n")
