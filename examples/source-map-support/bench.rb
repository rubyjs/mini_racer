# frozen_string_literal: true

# From the repo root, with esbuild on PATH:
# bundle exec ruby -Ilib examples/source-map-support/bench.rb [contexts]
require "benchmark"
require "mini_racer"
require "objspace"
require "open3"

# The first reference to window fails near the top. Skip the app to exercise
# a second location at the very end of the same source map.
app = File.read("benchmark/exec_js_uglify/helper_files/discourse_app.js")
bundle, status =
  Open3.capture2(
    "esbuild",
    "--minify",
    "--sourcemap=inline",
    "--sourcefile=discourse_app.js",
    "--log-level=error",
    stdin_data:
      "function run(late) { if (!late) {#{app}\n} throw new Error('end'); }"
  )
abort "esbuild failed" unless status.success?

def trigger(context, late, expected)
  context.call("run", late)
  abort "Expected the fixture to throw"
rescue MiniRacer::RuntimeError => error
  frame = error.backtrace.first
  raise unless frame.include?(expected)
  frame
end

def ruby_bytes
  GC.start
  ObjectSpace.memsize_of_all
end

def measure(bundle, count, enabled)
  contexts = Array.new(count) { MiniRacer::Context.new(source_maps: enabled) }
  expected = enabled ? "discourse_app.js:" : "bundle.js:"
  before = ruby_bytes
  load_time =
    Benchmark.realtime do
      contexts.each { |ctx| ctx.eval(bundle, filename: "bundle.js") }
    end
  loaded = ruby_bytes - before
  puts "\nsource_maps: #{enabled}, #{count} contexts"
  printf "load: %.1f ms/context; extra Ruby heap: %.2f MiB total\n",
         load_time * 1000 / count,
         loaded.fdiv(1024**2)

  [false, true].each do |late|
    frame = nil
    cold =
      Benchmark.realtime { frame = trigger(contexts.first, late, expected) }
    contexts.drop(1).each { |ctx| trigger(ctx, late, expected) }
    warm =
      Benchmark.realtime do
        100.times { |i| trigger(contexts[i % count], late, expected) }
      end
    puts frame
    printf "first: %.2f ms; cached: %.3f ms\n", cold * 1000, warm * 10
  end

  retained = ruby_bytes - before
  heap =
    contexts.sum do |ctx|
      ctx.low_memory_notification
      ctx.heap_stats[:used_heap_size]
    end
  printf "extra Ruby heap: %.2f MiB total; V8 heap: %.2f MiB/context\n",
         retained.fdiv(1024**2),
         heap.fdiv(count * (1024**2))
ensure
  contexts&.each(&:dispose)
end

count = Integer(ARGV.fetch(0, "4"))
abort "Expected a positive context count" unless count.positive?
puts "#{bundle.bytesize} bytes including the inline map"
measure(bundle, count, false)
measure(bundle, count, true)
