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
  V8Build::Engine.new.prepare(
    File.join(V8Build::ROOT, "lib/mini_racer/engine"),
    download: ENV["MINI_RACER_DOWNLOAD_ENGINE"] == "1"
  )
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
