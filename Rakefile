require "bundler/gem_tasks"
require "minitest/test_task"

CLEAN.add("lib/**/*.{so,bundle}", "pkg")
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

Rake::Task["release"].clear
task :release do
  abort "This branch is an experiment and can't be released"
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
  Rake::ExtensionTask.new("mini_racer_extension", gem) do |ext|
    ext.source_pattern = "{Cargo.{toml,lock},build.rs,src/**/*.{rs,js}}"
    ext.no_native = true
  end
end

# via http://blog.flavorjon.es/2009/06/easily-valgrind-gdb-your-ruby-c.html
namespace :test do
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
      "{benchmark,lib,test}/**/*.rb",
      "*.gemspec",
      "Rakefile",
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

  desc "check Rust formatting and run Clippy"
  task :rust do
    cd "ext/mini_racer_extension" do
      sh "cargo", "fmt", "--check"
      sh "cargo", "clippy", "--locked", "--", "--deny", "warnings"
    end
  end
end
