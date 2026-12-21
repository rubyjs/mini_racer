# frozen_string_literal: true

# Promote exactly the files tested by this run. An interrupted publication is
# resumable with the SAME artifacts, never by replacing a published version.
require "net/http"
require "rubygems/package"
require_relative "engine"
require_relative "../../lib/mini_racer/version"

version = MiniRacer::VERSION
unless ENV.fetch("GITHUB_REF") == "refs/tags/v#{version}"
  abort "Expected release tag v#{version}"
end
platforms = V8Build::MATRIX.fetch("platforms") + ["ruby"]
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

def published?(file, platform, version)
  response =
    Net::HTTP.get_response(
      URI("https://rubygems.org/api/v1/versions/mini_racer.json")
    )
  response.value
  record =
    JSON
      .parse(response.body)
      .find { |row| row["number"] == version && row["platform"] == platform }
  return false unless record
  unless Digest::SHA256.file(file).hexdigest == record.fetch("sha")
    abort "Checksum mismatch for #{file}"
  end
  true
end

# Detect a version collision on ANY platform before the first upload.
pending =
  platforms.reject do |platform|
    published?(gems.fetch(platform), platform, version)
  end

# The source gem is last, only after every native SHA has been read back.
pending.each do |platform|
  file = gems.fetch(platform)
  system("gem", "push", "--host", "https://rubygems.org", file, exception: true)
  unless 12.times.any? {
           sleep 5
           published?(file, platform, version)
         }
    abort "Registry did not confirm #{file}; retry with these same artifacts"
  end
end
