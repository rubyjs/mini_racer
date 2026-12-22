# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require_relative "../engine"

# Runs the real task on local Git repositories, with a stand-in for GitHub.
class ReleaseTest < Minitest::Test
  LOCK =
    V8Build::MATRIX
      .fetch("platforms")
      .to_h { |platform| [platform, V8Build::Engine.new(platform).metadata] }

  GH = <<~'RUBY'
    #!/usr/bin/env ruby
    require "json"
    Dir.chdir(ENV.fetch("FAKE_GITHUB"))
    state = JSON.parse(File.read("state.json"))
    at_exit { File.write("state.json", JSON.generate(state)) }
    git = ->(*args) { IO.popen(["git", "-C", "bot", *args], &:read).strip }

    # GitHub shows runs and retries a little late. Every look moves them along.
    start = ->(run) do
      attempt = run["attempt"].to_i + 1
      run["steps"] = [
        { attempt: attempt, status: "queued" },
        { status: "waiting" },
        { status: "completed" }
      ]
      run
    end
    finish = ->(run) do
      operation = run["displayTitle"]
      failed = state["failures"].delete(operation)
      run["conclusion"] = failed ? "failure" : "success"
      next if failed || operation != "refresh-engines"
      git.("checkout", "-q", "-B", "automation/v8", "origin/main")
      File.write("bot/engines.lock", File.read("engines.lock"))
      git.("commit", "-qam", "Lock")
      git.("push", "-qf", "origin", "automation/v8")
      commit = git.("rev-parse", "HEAD")
      state["pulls"] = [{ number: 7, headRefOid: commit, isCrossRepository: false }]
    end

    git.("fetch", "-q", "--tags", "origin")
    case ARGV
    in ["variable", "list", *]
      puts JSON.generate(state["variables"])
    in ["pr", "list", *]
      puts JSON.generate(state["pulls"])
    in ["pr", "merge", "7", "--squash", "--match-head-commit", commit, *]
      state["calls"] << "merge"
      state["pulls"].clear
      git.("checkout", "-q", "-B", "main", "origin/main")
      git.("merge", "-q", "--squash", commit)
      git.("commit", "-qm", "Lock (#7)")
      git.("push", "-q", "origin", "main")
    in ["workflow", "run", "ci.yml", "--ref", ref, "-f", input, *]
      operation = input.delete_prefix("operation=")
      state["calls"] << "#{operation} on #{ref}"
      ref = "origin/main" if ref == "main"
      run = {
        displayTitle: operation,
        commit: git.("rev-parse", "#{ref}^{commit}"),
        databaseId: state["runs"].size + 1,
        url: "https://example.test/#{operation}"
      }
      state["runs"].unshift(start.(run))
    in ["run", "rerun", id, "--failed", *]
      run = state["runs"].find { |r| r["databaseId"] == id.to_i }
      state["calls"] << "retry #{run["displayTitle"]}"
      start.(run)
    in ["run", "list", *, "--commit", commit, "--json", _, "-R", _]
      runs = state["runs"].select { |r| r["commit"] == commit }
      waiting = runs.any? { |r| r["status"] == "waiting" }
      abort "offline" if waiting && state["failures"].delete("network")
      puts JSON.generate(runs.select { |r| r["status"] })
      runs.each do |run|
        step = run["steps"].shift or next
        run.merge!(step)
        finish.(run) if run["status"] == "completed"
      end
    end
  RUBY

  def setup
    @dir = Dir.mktmpdir("mini-racer-release-")
    @origin = File.join(@dir, "rubyjs/mini_racer.git")
    @checkout = File.join(@dir, "checkout")
    @bot = File.join(@dir, "bot")
    @env = {
      "PATH" => "#{@dir}:#{ENV.fetch("PATH")}",
      "FAKE_GITHUB" => @dir,
      "RUBYOPT" => nil,
      "BUNDLER_SETUP" => nil,
      "GIT_CONFIG_GLOBAL" => File::NULL,
      "GIT_CONFIG_NOSYSTEM" => "1"
    }
    %w[AUTHOR COMMITTER].each do |role|
      @env["GIT_#{role}_NAME"] = "Test"
      @env["GIT_#{role}_EMAIL"] = "test@example.test"
    end
    File.write(File.join(@dir, "gh"), GH, perm: 0o755)
    File.write(File.join(@dir, "engines.lock"), JSON.generate(LOCK))
    enabled = { name: "MINI_RACER_PROMOTION", value: "enabled" }
    update(variables: [enabled], runs: [], pulls: [], failures: [], calls: [])

    sources = "{v8.lock,tools/v8/**/*,ext/mini_racer_extension/*.{cc,h}}"
    Dir.glob(sources, base: V8Build::ROOT) do |file|
      source = File.join(V8Build::ROOT, file)
      write(file, File.binread(source)) if File.file?(source)
    end
    write("engines.lock", "{}")
    git("init", "-q", "--bare", "-b", "main", dir: @origin)
    git("init", "-q", "-b", "main")
    git("remote", "add", "origin", @origin)
    commit("Start")
    git("push", "-q", "-u", "origin", "main")
    git("clone", "-q", @origin, ".", dir: @bot)
    commit_version("9.0.0.pre1")
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def test_builds_engines_then_tags_and_publishes
    out, = release
    assert_equal ["refresh-engines on main", "merge", "publish on v9.0.0.pre1"],
                 calls
    assert_includes out, "It needs your approval there"
    assert_includes out,
                    "https://rubygems.org/gems/mini_racer/versions/9.0.0.pre1"
    tagged = git("rev-parse", "v9.0.0.pre1^{commit}", dir: @origin)
    assert_equal git("rev-parse", "main", dir: @origin), tagged
    assert_equal LOCK, JSON.parse(git("show", "#{tagged}:engines.lock"))

    # Nothing is left to do, and the next version can use the same engines.
    release
    assert_equal 3, calls.size
    commit_version("9.0.0.pre2")
    release
    assert_equal ["publish on v9.0.0.pre2"], calls.drop(3)
  end

  def test_running_it_again_only_retries_what_failed
    update(failures: %w[network refresh-engines publish])
    _, err = release(success: false)
    assert_includes err, "refresh-engines failed: https://example.test/refresh"
    assert_includes err, "Run this again to retry the failed jobs"
    _, err = release(success: false)
    assert_includes err, "publish failed"

    # It's tagged by now, so this doesn't have to wait for the release.
    git("checkout", "-q", "-B", "main", "origin/main", dir: @bot)
    git("commit", "-q", "--allow-empty", "-m", "More work", dir: @bot)
    git("push", "-q", "origin", "main", dir: @bot)
    release
    assert_equal [
                   "refresh-engines on main",
                   "retry refresh-engines",
                   "merge",
                   "publish on v9.0.0.pre1",
                   "retry publish"
                 ],
                 calls
  end

  def test_only_merges_the_workflows_own_checksums
    lock = { "engines.lock" => JSON.generate(LOCK) }
    [
      pull(lock).merge(isCrossRepository: true),
      pull(lock.merge("Rakefile" => "raise")),
      pull("engines.lock" => "{\"x86_64-linux-gnu\": {}}")
    ].each do |other|
      update(pulls: [other], failures: ["refresh-engines"])
      release(success: false)
      refute_includes calls, "merge"
    end

    # There's no need to build these again.
    update(pulls: [pull(lock)], calls: [])
    release
    assert_equal ["merge", "publish on v9.0.0.pre1"], calls
  end

  def test_stops_before_changing_anything
    start = git("rev-parse", "main", dir: @origin)
    refused = ->(message) do
      _, err = release(success: false)
      assert_includes err, message
      assert_empty calls
      assert_equal start, git("rev-parse", "main", dir: @origin)
      assert_empty git("tag", dir: @origin)
    end

    write("notes.txt", "draft")
    refused.call("Commit these first:\n?? notes.txt")
    git("clean", "-qf")

    enabled = state["variables"]
    update(variables: [])
    refused.call("gh variable set MINI_RACER_PROMOTION")
    update(variables: enabled)

    git("switch", "-q", "-c", "feature")
    refused.call("Switch to main first")
    git("switch", "-q", "main")

    write("CHANGELOG", "- Unreleased\n")
    commit("Forgot the changelog")
    refused.call("Add 9.0.0.pre1 and its date to the CHANGELOG first")
  end

  def test_a_released_version_needs_a_bump
    release
    write("notes.txt", "More work")
    commit("More work")
    _, err = release(success: false)
    assert_includes err, "v9.0.0.pre1 is already on another commit. Bump"
    assert_equal 3, calls.size
  end

  def test_rake_release_replaces_bundlers_task
    script = <<~'RUBY'
      require "rake"
      Rake.application.init("rake", ["--silent"])
      Rake.application.load_rakefile
      task = Rake::Task["release"]
      puts task.prerequisites.size, task.actions.size
    RUBY
    out, err, status =
      Open3.capture3(RbConfig.ruby, "-e", script, chdir: V8Build::ROOT)
    assert status.success?, err
    assert_equal %w[0 1], out.split
  end

  private

  def release(success: true)
    script = <<~'RUBY'
      module Kernel
        def sleep(*) = 0
      end
      require "./tools/v8/release"
      V8Build::Release.new.run
    RUBY
    out, err, status =
      Open3.capture3(@env, RbConfig.ruby, "-e", script, chdir: @checkout)
    assert_equal success, status.success?, out + err
    [out, err]
  end

  def commit_version(version)
    write("lib/mini_racer/version.rb", <<~RUBY)
      module MiniRacer
        VERSION = "#{version}"
      end
    RUBY
    write("CHANGELOG", "- #{version} - 01-02-2030\n")
    commit("Version #{version}")
  end

  # Pushes a commit with these files to the workflow's branch.
  def pull(files)
    git("switch", "-q", "-C", "automation/v8")
    files.each { |file, content| write(file, content) }
    commit("Lock")
    git("push", "-qf", "origin", "automation/v8")
    head = git("rev-parse", "HEAD")
    git("switch", "-q", "main")
    { number: 7, headRefOid: head, isCrossRepository: false }
  end

  def write(file, content)
    path = File.join(@checkout, file)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, content)
  end

  def commit(message)
    git("add", "-A")
    git("commit", "-qm", message)
  end

  def git(*args, dir: @checkout)
    FileUtils.mkdir_p(dir)
    out, err, status = Open3.capture3(@env, "git", *args, chdir: dir)
    assert status.success?, "git #{args.join(" ")}: #{err}"
    out.strip
  end

  def calls = state["calls"]

  def state = JSON.parse(File.read(File.join(@dir, "state.json")))

  def update(changes)
    path = File.join(@dir, "state.json")
    before = File.exist?(path) ? state : {}
    File.write(
      path,
      JSON.generate(before.merge(changes.transform_keys(&:to_s)))
    )
  end
end
