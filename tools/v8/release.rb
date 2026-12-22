# frozen_string_literal: true

require "open3"
require_relative "engine"
require_relative "../../lib/mini_racer/version"

module V8Build
  # `rake release` publishes the committed version through the Tests workflow.
  # Each step first checks whether it's already done, so that running it again
  # after a failure or Ctrl-C carries on from there.
  class Release
    class Error < StandardError
    end

    REPO = "rubyjs/mini_racer"
    LOCK_FILE = File.basename(LOCK)
    LOCK_BRANCH = "automation/v8"
    SETUP = <<~TEXT
      Publishing isn't set up yet. You only need to do this once:

      1. Add a trusted publisher at https://rubygems.org/gems/mini_racer/trusted_publishers
         Owner rubyjs, repository mini_racer, workflow ci.yml, environment rubygems.
      2. Add two environments at https://github.com/#{REPO}/settings/environments
         "engines", limited to the main branch.
         "rubygems", limited to v* tags, with yourself as a required reviewer.
      3. Run: gh variable set MINI_RACER_PROMOTION -R #{REPO} --body enabled
    TEXT

    def initialize(version = MiniRacer::VERSION)
      @version = version
      @tag = "v#{version}"
    end

    def run
      check
      # Once it's tagged, it doesn't matter what else gets merged.
      unless tagged
        push_main
        lock_engines
        push_tag
      end
      workflow("publish", @tag)
      puts "Released https://rubygems.org/gems/mini_racer/versions/#{@version}"
    rescue Error => e
      abort e.message
    rescue Interrupt
      abort "\nStopped waiting, but GitHub carries on. Run this again to pick it up."
    end

    private

    def check
      origin = git("remote", "get-url", "origin")
      unless origin.match?(%r{[:/]#{REPO}(\.git)?\z})
        raise Error, "The origin remote must be #{REPO}"
      end
      unless git("branch", "--show-current") == "main"
        raise Error, "Switch to main first"
      end
      changes = git("status", "--porcelain")
      raise Error, "Commit these first:\n#{changes}" unless changes.empty?
      changelog = File.read(File.join(ROOT, "CHANGELOG"))
      unless changelog.match?(/^- #{Regexp.escape(@version)} - \d/)
        raise Error, "Add #{@version} and its date to the CHANGELOG first"
      end
      if (commit = tagged) && commit != head
        raise Error,
              "#{@tag} is already on another commit. Bump lib/mini_racer/version.rb to release this one."
      end
      enabled = { "name" => "MINI_RACER_PROMOTION", "value" => "enabled" }
      variables = gh("variable", "list", "--json", "name,value")
      raise Error, SETUP unless variables.include?(enabled)
    end

    def push_main
      unless (pull_main - [LOCK_FILE]).empty?
        raise Error, "Pulled new commits. Check them, then run this again."
      end
      return if git("rev-parse", "origin/main") == head
      git("push", "--quiet", "origin", "main")
      puts "Pushed main"
    end

    # Fast-forwards to GitHub's main and returns the files that changed.
    def pull_main
      before = head
      git("fetch", "--quiet", "origin", "main")
      git("merge", "--quiet", "--ff-only", "origin/main")
      git("diff", "--name-only", before, "HEAD").lines(chomp: true)
    end

    def lock_engines
      return if locked?(File.read(LOCK))
      unless (pull = lock_pull)
        puts "V8 needs building for this release, which takes about 2 hours.",
             "Don't push to main until it's done."
        workflow("refresh-engines", "main")
        pull = lock_pull
      end
      unless pull
        raise Error,
              "No open pull request from #{LOCK_BRANCH} has this commit's engine checksums: https://github.com/#{REPO}/pulls"
      end
      number, commit = pull.values_at("number", "headRefOid")
      gh("pr", "merge", number.to_s, "--squash", "--match-head-commit", commit)
      pull_main
      unless locked?(File.read(LOCK))
        raise Error, "main changed. Run this again."
      end
      puts "Merged the engine checksums (##{number})"
    end

    # The workflow's pull request, if all it does is lock this commit's engines.
    def lock_pull
      fields = "number,headRefOid,isCrossRepository"
      pull =
        gh("pr", "list", "--head", LOCK_BRANCH, "--json", fields).find do |pr|
          !pr["isCrossRepository"]
        end
      return unless pull
      commit = pull["headRefOid"]
      git("fetch", "--quiet", "origin", LOCK_BRANCH)
      return unless git("diff", "--name-only", "HEAD...#{commit}") == LOCK_FILE
      pull if locked?(git("show", "#{commit}:#{LOCK_FILE}"))
    end

    def locked?(json)
      lock = JSON.parse(json)
      MATRIX
        .fetch("platforms")
        .all? do |platform|
          metadata = Engine.new(platform).metadata
          lock[platform]&.slice(*metadata.keys) == metadata
        end
    end

    def push_tag
      git("tag", "--force", "-m", "Version #{@version}", @tag)
      git("push", "--quiet", "origin", @tag)
      puts "Tagged #{@tag}"
    end

    # The commit that this version's tag is on, if GitHub has it.
    def tagged
      ref = "refs/tags/#{@tag}"
      git("ls-remote", "origin", ref, "#{ref}^{}").lines.last&.split&.first
    end

    # Runs an operation of the Tests workflow for this commit and waits for it.
    # Joins a run that's already there. If that one failed, only retries its
    # failed jobs, because the others may have taken hours.
    def workflow(operation, ref)
      run = latest(operation)
      if run.nil?
        input = "operation=#{operation}"
        gh("workflow", "run", "ci.yml", "--ref", ref, "-f", input)
        run = await(operation)
      elsif failed?(run)
        gh("run", "rerun", run["databaseId"].to_s, "--failed")
        run = await(operation, after: run["attempt"])
      end
      puts "Waiting for #{operation}: #{run["url"]}"
      asked = false
      until run["status"] == "completed"
        if run["status"] == "waiting" && !asked
          puts "It needs your approval there."
          asked = true
        end
        sleep 30
        run = poll(operation) || run
      end
      return unless failed?(run)
      raise Error,
            "#{operation} failed: #{run["url"]}\nRun this again to retry the failed jobs."
    end

    def failed?(run)
      run["status"] == "completed" && run["conclusion"] != "success"
    end

    # `run-name` in ci.yml makes the operation the title.
    def latest(operation)
      fields = "databaseId,displayTitle,attempt,status,conclusion,url"
      filters = %W[--workflow ci.yml --event workflow_dispatch --commit #{head}]
      gh("run", "list", *filters, "--json", fields).find do |run|
        run["displayTitle"] == operation
      end
    end

    # Losing the network for a moment shouldn't end a wait of two hours.
    def poll(operation)
      latest(operation)
    rescue Error
      nil
    end

    def await(operation, after: 0)
      20.times do
        run = latest(operation)
        return run if run && run["attempt"] > after
        sleep 3
      end
      raise Error,
            "#{operation} didn't start: https://github.com/#{REPO}/actions"
    end

    def head = git("rev-parse", "HEAD")

    def git(*args) = capture("git", *args)

    def gh(*args)
      out = capture("gh", *args, "-R", REPO)
      args.include?("--json") ? JSON.parse(out) : out
    end

    def capture(*command)
      out, err, status = Open3.capture3(*command, chdir: ROOT)
      return out.strip if status.success?
      name = command.take_while { |word| !word.start_with?("-") }.join(" ")
      raise Error, "#{name} failed: #{err.strip}"
    rescue Errno::ENOENT
      raise Error, "Install #{command.first} first"
    end
  end
end
