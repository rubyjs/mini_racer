# frozen_string_literal: true

require "mini_racer"

spec = Gem.loaded_specs.fetch("mini_racer")
puts "mini_racer #{MiniRacer::VERSION} (#{spec.platform}) on #{RUBY_DESCRIPTION}"
raise "Loaded libv8-node" if Gem.loaded_specs.key?("libv8-node")
if RUBY_ENGINE == "truffleruby"
  raise "TruffleRuby must not use V8" if defined?(MiniRacer::V8_VERSION)
else
  require "json"
  dir = File.join(spec.full_gem_path, "lib/mini_racer/engine")
  manifest = JSON.parse(File.read(File.join(dir, "manifest.json")))
  unless manifest.fetch("version") == MiniRacer::V8_VERSION
    raise "Wrong V8 version"
  end
  raise "Wrong V8 build" unless manifest.fetch("id") == MiniRacer::V8_BUILD_ID
  if ENV["EXPECTED_PLATFORM"]
    unless spec.platform.to_s == ENV.fetch("EXPECTED_PLATFORM")
      raise "Wrong gem platform"
    end
    raise "Unexpected build hook" unless spec.extensions.empty?
    abi = RUBY_VERSION.split(".").first(2).join(".")
    adapter =
      File.join(
        spec.full_gem_path,
        "lib/mini_racer",
        abi,
        "mini_racer_extension.#{RbConfig::CONFIG.fetch("DLEXT")}"
      )
    raise "Loaded wrong adapter" unless $LOADED_FEATURES.include?(adapter)
  end
  puts "V8 #{MiniRacer::V8_VERSION} (#{MiniRacer::V8_BUILD_ID})"
end
ctx = MiniRacer::Context.new
raise "Broken JS evaluation" unless ctx.eval("41 + 1") == 42
unless ctx.eval("Intl.NumberFormat('de-DE').format(1.5)") == "1,5"
  raise "Missing ICU data"
end
if RUBY_ENGINE == "ruby"
  unless ctx.eval(
           "WebAssembly.validate(new Uint8Array([0,97,115,109,1,0,0,0]))"
         )
    raise "Missing WebAssembly"
  end
  unless ctx.eval(
           "Temporal.ZonedDateTime.from('2026-01-01T12:00[Australia/Sydney]').offset"
         ) == "+11:00"
    raise "Missing Temporal time zone support"
  end
end
ctx.dispose
