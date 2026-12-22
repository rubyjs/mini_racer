require "bundler/gem_tasks"
require "minitest/test_task"

CLEAN.add("{ext,lib}/**/*.{o,so,bundle}", "lib/mini_racer/engine", "pkg")
CLOBBER.add("Gemfile.lock")

# partial-loads-ok and undef-value-errors necessary to ignore
# spurious (and eminently ignorable) warnings from the ruby interpreter
VALGRIND_BASIC_OPTS =
  "--num-callers=50 --error-limit=no \
                         --partial-loads-ok=yes --undef-value-errors=no"

Minitest::TestTask.create(:test) do |t|
  t.libs << "test"
  t.libs << "lib"
  t.test_globs = FileList["test/**/*_test.rb"]
  t.extra_args += ["--verbose"] if ENV["VERBOSE_MINITEST"]
end

task default: %i[compile test]

# Bundler's version only pushes the source gem. This one has CI build, test and
# push the native gems too.
Rake::Task["release"].clear
desc "Publish the committed version: V8 engines, tag and all gems"
task :release do
  require_relative "tools/v8/release"
  V8Build::Release.new.run
end

gem = Gem::Specification.load(File.dirname(__FILE__) + "/mini_racer.gemspec")

if RUBY_ENGINE == "truffleruby"
  task :compile do
    # noop
  end

  task :clean do
    # noop
  end
else
  require "rake/extensiontask"
  require_relative "tools/v8/engine"
  namespace :v8 do
    desc "Build the pinned upstream V8 engine (large checkout)"
    task :build do
      ruby "tools/v8/build.rb"
    end

    desc "Remove the local V8 checkout and engine cache"
    task :clean do
      rm_rf V8Build::WORK
      rm_rf "lib/mini_racer/engine"
    end

    desc "Cache a trusted engine from MINI_RACER_ENGINE_DIR for this checkout"
    task :import do
      if ENV["MINI_RACER_ENGINE_DIR"].to_s.empty?
        abort "Pass a trusted engine directory with bin/setup --engine DIR"
      end
      engine = V8Build::Engine.new
      engine.prepare(engine.output)
    end

    desc "Stage a local or checksum-locked engine for development"
    task :prepare do
      V8Build::Engine.new.prepare("lib/mini_racer/engine", download: true)
    rescue RuntimeError => error
      # The remaining lines are advice for gem installs, not for a checkout.
      problem = error.message.lines.first.strip
      if ENV["MINI_RACER_ENGINE_DIR"]
        abort "#{problem}\nCheck or unset MINI_RACER_ENGINE_DIR=#{ENV["MINI_RACER_ENGINE_DIR"]}"
      end
      abort <<~MESSAGE
        #{problem}

        Build it with:

          bundle exec rake v8:build compile

        The first build downloads several GB. Later builds are incremental, so don't clean.
        Already have a matching build? Run: bin/setup --engine DIR
        More options: tools/v8/README.md
      MESSAGE
    end
  end

  task compile: "v8:prepare"
  Rake::ExtensionTask.new("mini_racer_extension", gem) do |ext|
    ext.config_options << "--enable-adapter-only"
    ext.source_pattern = "*.{c,h}"
    ext.no_native = true
  end
end

# via http://blog.flavorjon.es/2009/06/easily-valgrind-gdb-your-ruby-c.html
namespace :test do
  desc "run test suite with Address Sanitizer"
  task :asan do
    ENV["CONFIGURE_ARGS"] = [
      ENV["CONFIGURE_ARGS"],
      "--enable-asan"
    ].compact.join(" ")
    Rake::Task["compile"].invoke

    asan_path =
      `ldconfig -N -p |grep libasan | grep -v 32 | sed 's/.* => \\(.*\\)$/\\1/'`.chomp.split(
        "\n"
      )[
        -1
      ]

    cmdline = "env LD_PRELOAD=\"#{asan_path}\" ruby test/test_leak.rb"
    puts cmdline
    system cmdline

    cmdline = "env LD_PRELOAD=\"#{asan_path}\" rake test"
    puts cmdline
    system cmdline
  end
  desc "run test suite under valgrind with basic ruby options"
  task valgrind: :compile do
    cmdline = "valgrind #{VALGRIND_BASIC_OPTS} ruby test/test_leak.rb"
    puts cmdline
    system cmdline
  end

  desc "run test suite under valgrind with leak-check=full"
  task valgrind_leak_check: :compile do
    cmdline =
      "valgrind #{VALGRIND_BASIC_OPTS} --leak-check=full ruby test/test_leak.rb"
    puts cmdline
    require "open3"
    _, stderr = Open3.capture3(cmdline)

    section = ""
    stderr
      .split("\n")
      .each do |line|
        if line =~ %r{==.*==\s*$}
          if (section =~ /mini_racer|SUMMARY/)
            puts
            puts section
            puts
          end
          section = ""
        else
          section << line << "\n"
        end
      end
  end
end

desc "run Ruby linters"
task lint: %w[lint:stree lint:rubocop]

namespace :lint do
  ruby_files =
    FileList[
      "{benchmark,lib,test,tools}/**/*.rb",
      "tools/v8/*.rake",
      "*.gemspec",
      "Rakefile",
      "bin/v8",
      "ext/*/extconf.rb"
    ]

  desc "check Ruby formatting with Syntax Tree"
  task :stree do
    sh "bundle", "exec", "stree", "check", *ruby_files
  end

  desc "run RuboCop"
  task :rubocop do
    sh "bundle", "exec", "rubocop", "--lint", *ruby_files
  end

  desc "Run clang-tidy on the Ruby adapter"
  task :clang_tidy do
    headers = RbConfig::CONFIG.values_at("rubyhdrdir", "rubyarchhdrdir")
    sh "clang-tidy",
       "ext/mini_racer_extension/mini_racer_extension.c",
       "--",
       *headers.map { |path| "-I#{path}" }
  end
end
