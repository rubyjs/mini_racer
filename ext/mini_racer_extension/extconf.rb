# frozen_string_literal: true

require "mkmf"

if RUBY_ENGINE == "truffleruby"
  File.write("Makefile", dummy_makefile($srcdir).join)
  return
end

# Rake and the cross compiler stage engines separately. For an actual source
# gem the user must explicitly supply a build or opt in to a verified download.
adapter_only = enable_config("adapter-only", false)
unless adapter_only
  require_relative "../../tools/v8/engine"
  begin
    V8Build::Engine.new.prepare(
      File.join(V8Build::ROOT, "lib/mini_racer/engine"),
      download: ENV["MINI_RACER_DOWNLOAD_ENGINE"] == "1"
    )
  rescue RuntimeError => e
    abi = RUBY_VERSION.split(".").first(2).join(".")
    newest = V8Build::MATRIX.fetch("ruby").map { |v| Gem::Version.new(v) }.max
    if Gem::Version.new(abi) > newest &&
         e.message.start_with?("No matching mini_racer engine")
      raise e.message.sub(
              /^Prefer the native gem:.*$/,
              "This version of mini_racer only ships native gems up to Ruby #{newest} (running Ruby #{abi}); update mini_racer for a native gem."
            ),
            cause: nil
    end
    raise
  end
end

$srcs = ["mini_racer_extension.c"]
$CFLAGS << " -fvisibility=hidden -fno-strict-aliasing"
have_library("pthread")
have_library("dl", "dlopen") unless RUBY_PLATFORM.include?("darwin")
$CFLAGS << " -O0 -ggdb3" if enable_config("debug") || enable_config("asan")
if enable_config("asan")
  $CFLAGS << " -fsanitize=address"
  $LDFLAGS << " -fsanitize=address"
end
# A packaged adapter resolves Ruby symbols from the running interpreter,
# which may itself have been statically linked. Never embed the builder's path.
$LIBRUBYARG = "" if adapter_only
create_makefile "mini_racer_extension"
