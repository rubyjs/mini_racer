# frozen_string_literal: true

require "mini_racer"

spec = Gem.loaded_specs.fetch("mini_racer")
puts "mini_racer #{MiniRacer::VERSION} (#{spec.platform}) on #{RUBY_DESCRIPTION}"
raise "Loaded libv8-node" if Gem.loaded_specs.key?("libv8-node")
if RUBY_ENGINE == "truffleruby"
  raise "TruffleRuby must not use V8" if defined?(MiniRacer::V8_VERSION)
else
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
