# coding: utf-8
lib = File.expand_path("../lib", __FILE__)
$LOAD_PATH.unshift(lib) unless $LOAD_PATH.include?(lib)
require "mini_racer/version"

Gem::Specification.new do |spec|
  spec.name = "mini_racer"
  spec.version = MiniRacer::VERSION
  spec.authors = ["Sam Saffron"]
  spec.email = ["sam.saffron@gmail.com"]

  spec.summary = "Minimal embedded v8 for Ruby"
  spec.description = "Minimal embedded v8 engine for Ruby"
  spec.homepage = "https://github.com/rubyjs/mini_racer"
  spec.license = "MIT"

  spec.metadata = {
    # An experiment. No gem of it may reach RubyGems.
    "allowed_push_host" => "https://rubygems.invalid",
    "bug_tracker_uri" => "https://github.com/rubyjs/mini_racer/issues",
    "changelog_uri" =>
      "https://github.com/rubyjs/mini_racer/blob/v#{spec.version}/CHANGELOG",
    "documentation_uri" =>
      "https://www.rubydoc.info/gems/mini_racer/#{spec.version}",
    "source_code_uri" =>
      "https://github.com/rubyjs/mini_racer/tree/v#{spec.version}"
  }

  spec.files =
    Dir[
      "lib/**/*.rb",
      "ext/mini_racer_extension/{Cargo.toml,Cargo.lock,build.rs,extconf.rb}",
      "ext/mini_racer_extension/src/**/*.{rs,js}",
      "README.md",
      "LICENSE.txt",
      "CHANGELOG",
      "CODE_OF_CONDUCT.md"
    ].select { |f| File.file?(f) }
  spec.require_paths = ["lib"]

  spec.add_dependency "rb_sys", "~> 0.9.130"

  spec.add_development_dependency "bundler"
  spec.add_development_dependency "rake", ">= 12.3.3"
  spec.add_development_dependency "minitest", "~> 5.0"
  spec.add_development_dependency "rake-compiler"
  spec.add_development_dependency "activesupport", "> 6"
  spec.add_development_dependency "m"
  spec.add_development_dependency "rubocop"
  spec.add_development_dependency "syntax_tree"

  spec.extensions = ["ext/mini_racer_extension/extconf.rb"]
  spec.required_ruby_version = ">= 3.3"
end
