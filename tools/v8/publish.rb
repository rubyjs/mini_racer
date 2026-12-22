# frozen_string_literal: true

# Push exactly the files tested by this run, and only if all of them are there.
# An interrupted publication is resumable with the SAME artifacts, never by
# replacing a published version.
require "net/http"
require "open3"
require "rubygems/package"
require_relative "engine"
require_relative "../../lib/mini_racer/version"

def git(*args)
  out, status = Open3.capture2("git", *args)
  abort "git #{args.join(" ")} failed" unless status.success?
  out
end

# The checksums of a version's gems on RubyGems, by platform.
def published(version)
  uri = URI("https://rubygems.org/api/v1/versions/mini_racer.json")
  response = Net::HTTP.get_response(uri)
  response.value
  JSON
    .parse(response.body)
    .select { |row| row["number"] == version }
    .to_h { |row| row.values_at("platform", "sha") }
end

def published?(file, platform, version)
  sha = published(version)[platform]
  return false unless sha
  unless Digest::SHA256.file(file).hexdigest == sha
    abort "RubyGems already has a different #{File.basename(file)}. " \
            "Re-run the job that pushed it, or release a new version"
  end
  true
end

# Only true if RubyGems says so. It may just be down.
def nothing_published?(version)
  published(version).empty?
rescue StandardError
  false
end

def push(file, platform, version)
  # This also fails if an earlier attempt got through, so RubyGems decides.
  system("gem", "push", "--host", "https://rubygems.org", file)
  12.times.any? do
    sleep 5
    published?(file, platform, version)
  rescue StandardError => e
    warn "Can't reach RubyGems: #{e.message}"
  end
end

version = MiniRacer::VERSION
platforms = V8Build::MATRIX.fetch("platforms") + ["ruby"]
tag = "v#{version}"
ref = "refs/tags/#{tag}"
# The last line is the commit that an annotated tag is on.
tagged = git("ls-remote", "origin", ref, "#{ref}^{}").split[-2]
if tagged
  elsewhere = tagged != git("rev-parse", "HEAD").strip
  if elsewhere || (platforms - published(version).keys).empty?
    puts "::notice::Nothing to do, #{tag} is on #{tagged}"
    exit
  end
end

gems =
  Dir["pkg/*.gem"].to_h do |file|
    spec = Gem::Package.new(file).spec
    unless spec.name == "mini_racer" && spec.version.to_s == version &&
             File.basename(file) == spec.file_name
      abort "Unexpected gem #{file}"
    end
    [spec.platform.to_s, file]
  end
unless gems.keys.sort == platforms.sort && gems.size == Dir["pkg/*.gem"].size
  abort "Incomplete release"
end

# Detect a version collision on ANY platform before the first upload.
pending =
  platforms.reject do |platform|
    published?(gems.fetch(platform), platform, version)
  end

# From here on, no other run releases this version. GitHub refuses the tag if the
# workflow on main has changed since this commit. Nothing is out yet then, and
# main's newest run releases the version instead.
unless tagged
  email = "41898282+github-actions[bot]@users.noreply.github.com"
  user = %W[-c user.name=github-actions -c user.email=#{email}]
  git(*user, "tag", "--force", "-m", "Version #{version}", tag)
  git("push", "origin", tag)
end

# RubyGems takes one gem at a time, so don't let a hiccup leave the release half
# done. The source gem is last, only after every native SHA has been read back.
pending.each do |platform|
  file = gems.fetch(platform)
  next if 5.times.any? { push(file, platform, version) }
  if nothing_published?(version)
    git("push", "--delete", "origin", tag)
    abort "RubyGems took none of the gems, so #{tag} can still be released from main"
  end
  abort "RubyGems didn't confirm #{file}. Re-run this job to push the rest, or release a new version"
end
