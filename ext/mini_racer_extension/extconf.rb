# frozen_string_literal: true

require "mkmf"

if RUBY_ENGINE == "truffleruby"
  File.write("Makefile", dummy_makefile($srcdir).join)
  return
end

require "rb_sys/mkmf"

create_rust_makefile("mini_racer_extension") do |config|
  config.extra_cargo_args += ["--locked"]
  # Rust links musl statically by default, which rules out a shared library.
  if RUBY_PLATFORM.include?("musl")
    config.extra_rustflags += %w[-C target-feature=-crt-static]
  end
end
