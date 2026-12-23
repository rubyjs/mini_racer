# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "rubygems/package"
require_relative "../engine"

# Runs the scripts behind a release on local Git repositories, with stand-ins
# for GitHub and RubyGems.
class ReleaseTest < Minitest::Test
  PLATFORMS = V8Build::MATRIX.fetch("platforms")

  GH = <<~'SH'
    #!/bin/bash
    cd "$FAKE" || exit
    echo "$*" >> calls
    case "$1 $2" in
      "release view") [[ -e $3 ]] ;;
      "release create") touch "$3" ;;
      "pr view") exit 1 ;;
      "pr merge")
        if [[ -e busy ]]; then rm busy; exit 1; fi
        git -C origin update-ref refs/heads/main refs/heads/automation/v8 ;;
      "run list")
        [[ ! -e unavailable ]] || exit 1
        # Apply the workflow's actual event filter to runs at this SHA.
        awk -v sha="$6" '$1 == sha {print ($2 ? $2 : "push")}' runs |
          jq -R '{event: .}' | jq -s "${!#}" ;;
      "workflow run") git -C origin rev-parse main >> runs ;;
    esac
  SH

  # Like RubyGems, this never takes the same gem twice.
  GEM = <<~'SH'
    #!/bin/bash
    cd "$FAKE" || exit
    file=$OLDPWD/$4
    read -r failures name < failures
    if [[ $failures != 0 && $file == *$name* ]]; then
      echo "$((failures - 1)) $name" > failures
      exit 1
    fi
    git -C origin tag >> tagged
    [[ ! -e registry/${file##*/} ]] || exit 1
    cp "$file" registry/
    echo "${file##*/}" >> pushed
    [[ $file != *musl* ]]
  SH

  RUBYGEMS = <<~'RUBY'
    require "net/http"
    require "rubygems/package"
    module Kernel
      def sleep(*) = system(ENV.fetch("ON_SLEEP", "true"))
    end
    def (Net::HTTP).get_response(*)
      raise SocketError if File.exist?(File.join(ENV.fetch("FAKE"), "offline"))
      rows =
        Dir[File.join(ENV.fetch("FAKE"), "registry/*.gem")].map do |file|
          spec = Gem::Package.new(file).spec
          sha = Digest::SHA256.file(file).hexdigest
          { number: spec.version.to_s, platform: spec.platform.to_s, sha: sha }
        end
      Struct.new(:body) { def value = nil }.new(JSON.generate(rows))
    end
  RUBY

  # GitHub doesn't let CI tag a commit that has another workflow than main.
  HOOK = <<~'SH'
    #!/bin/sh
    case $1:$3 in
      refs/tags/*:*[!0]*) git diff --quiet main "$3" -- .github ;;
    esac
  SH

  BUILD = <<~'RUBY'
    require "./tools/v8/engine"
    V8Build::MATRIX.fetch("platforms").each do |platform|
      engine = V8Build::Engine.new(platform)
      sha = Digest::SHA256.hexdigest("built")
      manifest = engine.metadata.merge("sha256" => sha, "notice_sha256" => sha)
      Dir.chdir(FileUtils.mkdir_p("built/engine-#{platform}").first) do
        File.write(engine.filename, "built")
        File.write("NOTICE.txt", "built")
        File.write("manifest.json", JSON.generate(manifest))
      end
    end
  RUBY

  def setup
    @dir = Dir.mktmpdir("mini-racer-release-")
    @checkout = File.join(@dir, "checkout")
    @env = {
      "FAKE" => @dir,
      "PATH" => "#{@dir}/bin:#{ENV.fetch("PATH")}",
      "RUBYOPT" => nil,
      "BUNDLER_SETUP" => nil,
      "GIT_CONFIG_GLOBAL" => File::NULL,
      "GIT_CONFIG_NOSYSTEM" => "1",
      "GITHUB_SERVER_URL" => "https://github.test",
      "GITHUB_REPOSITORY" => "rubyjs/mini_racer",
      "GITHUB_RUN_ID" => "1",
      "GITHUB_STEP_SUMMARY" => File.join(@dir, "summary")
    }
    %w[bin registry checkout].each { |d| FileUtils.mkdir(File.join(@dir, d)) }
    { gh: GH, gem: GEM, sleep: "#!/bin/sh" }.each do |name, script|
      File.write(File.join(@dir, "bin", name.to_s), script, perm: 0o755)
    end
    File.write(rubygems, RUBYGEMS)
    %w[calls runs pushed tagged].each { |f| File.write(File.join(@dir, f), "") }
    fail_uploads(0)

    origin = File.join(@dir, "origin")
    run!("git", "init", "-q", "--bare", "-b", "main", origin)
    FileUtils.mkdir_p(File.join(origin, "hooks"))
    File.write(File.join(origin, "hooks/update"), HOOK, perm: 0o755)
    git("init", "-q", "-b", "main")
    git("remote", "add", "origin", origin)
    sources = "{v8.lock,tools/v8/**/*,ext/mini_racer_extension/*.{cc,h}}"
    files =
      Dir
        .glob(sources, base: V8Build::ROOT)
        .select { |file| File.file?(File.join(V8Build::ROOT, file)) }
        .to_h { |file| [file, File.binread(File.join(V8Build::ROOT, file))] }
    push(files.merge(".gitignore" => "built\npkg\n", "engines.lock" => "{}"))
    push(version("9.0.0.pre1"))
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def test_a_new_version_locks_its_engines_and_gets_published
    assert_equal "refresh-engines", plan
    build
    push("README.md" => "More work")
    File.write(File.join(@dir, "busy"), "")
    promote("refresh-engines")
    assert_equal "More work", git("show", "origin/main:README.md")
    # Without this, GitHub asks to approve a pointless run for the pull request.
    assert_includes git("log", "-1", "--format=%B", "origin/main"), "[skip ci]"
    assert_equal PLATFORMS.size, calls.grep(/^release create engine-/).size
    assert_equal "workflow run ci.yml --ref main", calls.last

    # That starts this run.
    assert_equal "publish", plan
    package("9.0.0.pre1")
    publish
    commit = git("rev-parse", "origin/main")
    assert_equal commit, git("rev-parse", "v9.0.0.pre1^{commit}")
    assert_equal PLATFORMS.size + 1, log("pushed").size
    assert_equal "mini_racer-9.0.0.pre1.gem", log("pushed").last
    # So that no other run can get in between.
    assert_equal ["v9.0.0.pre1"] * (PLATFORMS.size + 1), log("tagged")

    assert_equal "verify", plan
    push(version("9.0.0.pre2"))
    assert_equal "publish", plan
  end

  def test_a_release_needs_a_changelog_entry
    push("CHANGELOG" => "- Unreleased\n- 8.0.0 - 01-02-2029\n")
    _, err = run_plan(success: false)
    assert_includes err, "Add 9.0.0.pre1 and its date to the CHANGELOG"
  end

  def test_leaves_a_changed_engine_to_the_next_run
    build
    push("ext/mini_racer_extension/mini_racer_v8.cc" => "new bridge")
    promote("refresh-engines")
    assert_empty calls.grep(/^(release|pr|workflow)/)
    assert_includes File.read(@env["GITHUB_STEP_SUMMARY"]),
                    "engine inputs changed on main"
  end

  def test_scheduled_run_cannot_publish_gems
    build
    promote("refresh-engines")
    File.write(
      File.join(@dir, "runs"),
      "#{git("rev-parse", "HEAD")} schedule\n"
    )
    before = calls.size
    promote("refresh-engines")
    assert_includes calls.drop(before), "workflow run ci.yml --ref main"
  end

  def test_a_failed_run_lookup_does_not_silently_skip_publication
    build
    File.write(File.join(@dir, "unavailable"), "")
    promote("refresh-engines", success: false)
    assert_empty calls.grep(/^workflow/)
  end

  def test_engines_are_locked_once
    build
    promote("refresh-engines")
    before = calls.size
    promote("refresh-engines")
    assert_empty calls.drop(before).grep(/^(release|pr|workflow)/)

    # Locked, but starting main's run failed.
    File.write(File.join(@dir, "runs"), "")
    promote("refresh-engines")
    assert_equal ["workflow run ci.yml --ref main"],
                 calls.drop(before).grep(/^(release|pr|workflow)/)
  end

  def test_v8_updates_wait_for_a_review
    @env["GITHUB_SHA"] = git("rev-parse", "HEAD")
    update = { "commit" => "1" * 40, "version" => "99.1.2.3" }
    pin = JSON.generate(V8Build::PIN.merge(update))
    write("v8.lock", pin)
    build
    promote("extended")
    assert_includes calls.last, "pr create --base main --head automation/v8"
    assert_includes calls.last, "Update bundled V8 to 99.1.2.3"
    assert_empty calls.grep(/^(pr merge|workflow)/)
    assert_equal @env["GITHUB_SHA"], git("rev-parse", "origin/main")

    push("README.md" => "More work")
    write("v8.lock", pin)
    before = calls.size
    promote("extended", success: false)
    assert_equal before, calls.size
  end

  def test_nothing_goes_out_without_all_gems
    package("9.0.0.pre1")
    FileUtils.rm(Dir[File.join(pkg, "*-arm64-darwin.gem")])
    assert_includes publish(success: false), "Incomplete release"
    assert_empty log("pushed")
    # So the same version can still go out once that's fixed.
    assert_empty tags

    # Someone may have pushed one of them by hand.
    package("9.0.0.pre1", summary: "By hand")
    file = File.join(pkg, "mini_racer-9.0.0.pre1.gem")
    FileUtils.cp(file, File.join(@dir, "registry"))
    package("9.0.0.pre1")
    assert_includes publish(success: false), "RubyGems already has a different"
    assert_empty log("pushed")
    assert_empty tags
  end

  def test_a_fixed_workflow_takes_over_the_release
    package("9.0.0.pre1")
    commit = git("rev-parse", "HEAD")
    push(".github/workflows/ci.yml" => "fixed")
    git("checkout", "-q", commit)
    publish(success: false)
    assert_empty log("pushed")
    assert_empty tags

    git("checkout", "-q", "main")
    publish
    assert_equal PLATFORMS.size + 1, log("pushed").size
  end

  def test_a_hiccup_does_not_leave_half_a_release
    package("9.0.0.pre1")
    fail_uploads(4)
    publish
    assert_equal PLATFORMS.size + 1, log("pushed").size
  end

  def test_half_a_release_can_only_continue_with_the_same_gems
    package("9.0.0.pre1")
    commit = git("rev-parse", "HEAD")
    fail_uploads(5)
    assert_includes publish(success: false), "Re-run this job to push the rest"
    pushed = log("pushed")
    assert_equal 4, pushed.size

    # Neither another run for this commit nor a later commit can add to that.
    FileUtils.mv(pkg, File.join(@dir, "pkg"))
    package("9.0.0.pre1", summary: "Rebuilt")
    assert_includes publish(success: false), "RubyGems already has a different"
    push(".github/workflows/ci.yml" => "fixed")
    publish
    assert_equal "verify", plan
    assert_equal pushed, log("pushed")

    git("checkout", "-q", commit)
    FileUtils.rm_r(pkg)
    FileUtils.mv(File.join(@dir, "pkg"), pkg)
    publish
    assert_equal pushed, log("pushed").first(4)
    assert_equal PLATFORMS.size + 1, log("pushed").size
  end

  def test_a_version_stays_free_if_rubygems_takes_no_gem
    package("9.0.0.pre1")
    fail_uploads(5, of: "")
    assert_includes publish(success: false), "RubyGems took none of the gems"
    assert_empty tags

    # But if RubyGems is down, some may be out.
    fail_uploads(5, of: "")
    @env["ON_SLEEP"] = "touch $FAKE/offline"
    assert_includes publish(success: false), "Re-run this job to push the rest"
    refute_empty tags
    @env["ON_SLEEP"] = "true"
    FileUtils.rm(File.join(@dir, "offline"))
    publish
    assert_equal PLATFORMS.size + 1, log("pushed").size
  end

  def test_only_one_run_releases_a_version
    package("9.0.0.pre1")
    publish
    package("9.0.0.pre1", summary: "Another run for this commit")
    publish
    push("README.md" => "More work")
    publish
    assert_equal PLATFORMS.size + 1, log("pushed").size
  end

  private

  def plan = run_plan.first[/^operation=(.+)$/, 1]

  def run_plan(success: true)
    script = %w[tools/v8/matrix.rb release]
    run_script("ruby", *script, success: success)
  end

  # What the engine jobs leave behind for the current commit.
  def build
    run!("ruby", "-e", BUILD)
  end

  # Runs on the newest main, whatever commit was built.
  def promote(operation, success: true)
    git("fetch", "-q", "origin")
    pin = File.read(File.join(@checkout, "v8.lock"))
    git("checkout", "-q", "-f", "-B", "main", "origin/main")
    write("v8.lock", pin) if operation == "extended"
    run_script("bash", "tools/v8/promote-engines", operation, success: success)
    git("fetch", "-q", "origin")
    git("checkout", "-q", "-f", "-B", "main", "origin/main")
  end

  def package(version, summary: "Test")
    FileUtils.mkdir_p(pkg)
    [*PLATFORMS, "ruby"].each do |platform|
      spec =
        Gem::Specification.new("mini_racer", version) do |s|
          s.platform = platform
          s.summary = summary
          s.authors = ["Test"]
        end
      file = File.join(pkg, spec.file_name)
      capture_io { Gem::Package.build(spec, true, false, file) }
    end
  end

  def publish(success: true)
    script = "tools/v8/publish.rb"
    _, err = run_script("ruby", "-r", rubygems, script, success: success)
    git("fetch", "-q", "--tags", "--force", "origin")
    err
  end

  def fail_uploads(count, of: "darwin")
    File.write(File.join(@dir, "failures"), "#{count} #{of}\n")
  end

  def tags = git("ls-remote", "--tags", "origin")

  def pkg = File.join(@checkout, "pkg")

  def rubygems = File.join(@dir, "rubygems.rb")

  def version(version)
    {
      "lib/mini_racer/version.rb" =>
        "module MiniRacer\n  VERSION = #{version.dump}\nend\n",
      "CHANGELOG" => "- #{version} - 01-02-2030\n"
    }
  end

  # GitHub starts a run for each of these.
  def push(files)
    files.each { |file, content| write(file, content) }
    git("add", "-A")
    git(*%w[-c user.name=Test -c user.email=test@example.test commit -qm Work])
    git("push", "-q", "origin", "main")
    File.write(
      File.join(@dir, "runs"),
      git("rev-parse", "HEAD") + "\n",
      mode: "a"
    )
  end

  def write(file, content)
    path = File.join(@checkout, file)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, content)
  end

  def calls = log("calls")

  def log(name) = File.readlines(File.join(@dir, name), chomp: true)

  def git(*args) = run!("git", *args)

  def run!(*command) = run_script(*command).first.strip

  def run_script(*command, success: true)
    out, err, status = Open3.capture3(@env, *command, chdir: @checkout)
    assert_equal success, status.success?, "#{command.join(" ")}\n#{out}#{err}"
    [out, err]
  end
end
