# frozen_string_literal: true

require "json"
require "net/http"
require "openssl"
require "tempfile"
require "uri"

class V8Resolver
  class Error < StandardError
  end

  DASH = "https://chromiumdash.appspot.com"
  V8 = "https://chromium.googlesource.com/v8/v8"
  HOSTS = %w[chromiumdash.appspot.com chromium.googlesource.com].freeze
  # ChromiumDash doesn't list Extended Stable for Linux, where Chrome only ships
  # Stable. It also mixes the next milestone's early releases in with the
  # current one, so look at enough of them to find the active branch.
  CH = {
    "extended" => ["Extended", "Mac", 10],
    "beta" => ["Beta", "Linux", 1]
  }.freeze
  SHA = /\A[0-9a-f]{40}\z/
  VER = /\A([1-9]\d*)\.(\d)\.(0|[1-9]\d*)(?:\.([1-9]\d*))?\z/
  REF =
    %r{\Arefs/(?:heads/(?:extended|beta)|branch-heads/[1-9]\d*\.\d|tags/[1-9]\d*\.\d\.(?:0|[1-9]\d*)(?:\.[1-9]\d*)?)\z}
  DEFS = %w[
    V8_MAJOR_VERSION
    V8_MINOR_VERSION
    V8_BUILD_NUMBER
    V8_PATCH_LEVEL
    V8_IS_CANDIDATE_VERSION
  ].freeze
  DEF_RE = /\A\s*#\s*define\s+(#{DEFS.join("|")})\b(.*)\z/
  VAL_RE = %r{\A\s+(0|[1-9]\d*)(?:\s*(?://.*|/\*.*\*/))?\s*\z}
  R_CODE = [429, 500, 502, 503, 504].freeze
  R_ERR = [
    Net::OpenTimeout,
    Net::ReadTimeout,
    Errno::ECONNRESET,
    EOFError,
    SocketError
  ].freeze

  def self.sha?(s) = s.is_a?(String) && SHA.match?(s)
  def self.must(ok, msg) = (raise Error, msg unless ok)

  def self.parse_version(s)
    m = s.is_a?(String) && VER.match(s)
    must(m, "Invalid V8 version: #{s.inspect}")
    [m[1].to_i, m[2].to_i, m[3].to_i, m[4] ? m[4].to_i : 0]
  end

  def self.read_lock(path)
    d = JSON.parse(File.read(path, encoding: Encoding::UTF_8))
    ok = d.is_a?(Hash) && d.keys.sort == %w[commit version] && sha?(d["commit"])
    must(ok, "Invalid lockfile: #{path}")
    parse_version(d["version"])
    d
  rescue JSON::ParserError, SystemCallError => e
    raise Error, "Failed to read #{path}: #{e.message}"
  end

  def self.write_lock(path, ver, sha)
    parse_version(ver)
    must(sha?(sha), "Invalid SHA")
    json = "#{JSON.pretty_generate("version" => ver, "commit" => sha)}\n"
    dir = File.dirname(File.expand_path(path))
    Tempfile.create(%w[.v8.lock. .tmp], dir) do |f|
      f.binmode
      f.write(json)
      f.close
      File.chmod(0o644, f.path)
      File.rename(f.path, path)
    end
  end

  def self.http_get(url, retries: 2, sleeper: Kernel.method(:sleep))
    u = URI.parse(url)
    ok = u.is_a?(URI::HTTPS) && !u.userinfo && HOSTS.include?(u.host&.downcase)
    must(ok, "Disallowed URL")
    ssl = {
      use_ssl: true,
      verify_mode: OpenSSL::SSL::VERIFY_PEER,
      open_timeout: 10,
      read_timeout: 15
    }
    0.upto(retries) do |i|
      res =
        Net::HTTP.start(u.host, u.port, **ssl) do |h|
          h.get(u.request_uri, "User-Agent" => "mini_racer-v8")
        end
      code = res.code.to_i
      if code == 200
        must(res.body.bytesize <= 1_048_576, "Response too large")
        return res.body
      end
      must(R_CODE.include?(code) && i < retries, "HTTP #{code}")
      sleeper.call(0.5 * (2**i))
    rescue *R_ERR => e
      raise Error, "HTTP failed: #{e.message}" if i >= retries
      sleeper.call(0.5 * (2**i))
    end
  rescue URI::InvalidURIError => e
    raise Error, "Invalid URL: #{e.message}"
  end

  def initialize(http: V8Resolver.method(:http_get)) = (@http = http)

  def resolve(channel: "extended", version: nil)
    must(CH.key?(channel), "Bad channel")
    tip = fetch_ref("refs/heads/#{channel}")
    br = fetch_header(tip)[:br]
    # V8 adds patches to the branch before it moves the channel to them.
    head = fetch_ref("refs/branch-heads/#{br}")
    must(ancestor?(tip, head), "Channel/branch mismatch")
    ship = fetch_shipped(channel, br)
    if version
      t = V8Resolver.parse_version(version)
      must("#{t[0]}.#{t[1]}" == br, "Version/branch mismatch")
      sha = fetch_ref("refs/tags/#{version}")
      must(ancestor?(sha, tip), "Not on branch #{br}")
    else
      sha = tip
    end
    hdr = fetch_header(sha)
    must(hdr[:c].zero? && hdr[:br] == br, "Invalid header/candidate")
    if version
      must(hdr[:v] == version, "Header/tag mismatch")
    else
      version = hdr[:v]
      must(fetch_ref("refs/tags/#{version}") == sha, "Unversioned tip")
    end
    must(ancestor?(ship, sha), "Shipped V8 not in history")
    if ship != sha
      sh = fetch_header(ship)
      ok = sh[:c].zero? && sh[:br] == br && (sh[:t] <=> hdr[:t]) <= 0
      must(ok, "Inconsistent shipped V8")
    end
    { "version" => version, "commit" => sha, "channel" => channel }
  end

  def update_lock(path, channel: "extended", version: nil)
    prev = File.exist?(path) ? V8Resolver.read_lock(path) : nil
    res = resolve(channel: channel, version: version)
    if prev && prev["version"] == res["version"]
      must(prev["commit"] == res["commit"], "Commit mismatch")
      return res.merge("changed" => false)
    end
    if channel == "extended" && prev
      pt = V8Resolver.parse_version(prev["version"])
      nt = V8Resolver.parse_version(res["version"])
      must((nt <=> pt) >= 0, "Refusing downgrade")
      ok = pt[0, 2] != nt[0, 2] || ancestor?(prev["commit"], res["commit"])
      must(ok, "Pinned commit not ancestor")
    end
    V8Resolver.write_lock(path, res["version"], res["commit"])
    res.merge("changed" => true)
  end

  private

  def must(ok, msg) = V8Resolver.must(ok, msg)

  def gjson(path)
    raw = @http.call("#{V8}#{path}")
    must(raw.is_a?(String) && raw.match?(/\A\)\]\}'\r?\n/), "Missing prefix")
    JSON.parse(raw.sub(/\A\)\]\}'\r?\n/, ""))
  rescue JSON::ParserError => e
    raise Error, "Invalid Gitiles JSON: #{e.message}"
  end

  # The V8 revision in the newest release built from this branch.
  def fetch_shipped(channel, br)
    ch, platform, num = CH.fetch(channel)
    u = "#{DASH}/fetch_releases?channel=#{ch}&platform=#{platform}&num=#{num}"
    d = JSON.parse(@http.call(u))
    must(d.is_a?(Array), "Inconsistent ChromiumDash")
    shipped =
      d.map do |e|
        e = {} unless e.is_a?(Hash)
        m = e["milestone"]
        sha = (e["hashes"].is_a?(Hash) ? e["hashes"]["v8"] : nil)
        ok =
          e["channel"] == ch && e["platform"] == platform && m.is_a?(Integer) &&
            m >= 10 && e["version"].is_a?(String) &&
            e["version"].start_with?("#{m}.") && V8Resolver.sha?(sha)
        must(ok, "Inconsistent ChromiumDash")
        ["#{m / 10}.#{m % 10}", sha]
      end
    _, sha = shipped.find { |branch, _| branch == br }
    must(sha, "No recent #{ch} release from V8 #{br}")
    sha
  rescue JSON::ParserError => e
    raise Error, "Invalid ChromiumDash JSON: #{e.message}"
  end

  def fetch_ref(ref)
    must(REF.match?(ref), "Disallowed ref")
    d = gjson("/+#{ref}?format=JSON")
    e = d.is_a?(Hash) && d[ref]
    must(e.is_a?(Hash), "Missing ref #{ref}")
    sha = e["peeled"] || e["value"]
    must(V8Resolver.sha?(e["value"]) && V8Resolver.sha?(sha), "Invalid ref SHA")
    sha
  end

  def fetch_header(sha)
    must(V8Resolver.sha?(sha), "Invalid SHA")
    raw = @http.call("#{V8}/+/#{sha}/include/v8-version.h?format=TEXT")
    b64 = raw.delete("\r\n")
    ok =
      !b64.empty? && (b64.bytesize % 4).zero? &&
        b64.match?(%r{\A[A-Za-z0-9+/]+={0,2}\z})
    must(ok, "Bad base64")
    txt = b64.unpack1("m0").force_encoding(Encoding::UTF_8)
    must(txt.valid_encoding? && !txt.include?("\0"), "Bad header")
    vals = {}
    txt.each_line(chomp: true) do |line|
      next unless (m = DEF_RE.match(line))
      v = VAL_RE.match(m[2])
      must(v && !vals.key?(m[1]), "Malformed #{m[1]}")
      vals[m[1]] = v[1].to_i
    end
    must((DEFS - vals.keys).empty?, "Incomplete v8-version.h")
    a, b, c, d, cand = vals.values_at(*DEFS)
    must([0, 1].include?(cand), "Bad candidate flag")
    ver = d.positive? ? "#{a}.#{b}.#{c}.#{d}" : "#{a}.#{b}.#{c}"
    { v: ver, t: V8Resolver.parse_version(ver), br: "#{a}.#{b}", c: cand }
  end

  def ancestor?(anc, desc)
    must(V8Resolver.sha?(anc) && V8Resolver.sha?(desc), "Invalid SHA")
    return true if anc == desc
    d = gjson("/+log/#{desc}..#{anc}?format=JSON&n=1")
    must(d.is_a?(Hash) && d["log"].is_a?(Array), "Invalid log")
    d["log"].empty? && !d.key?("next")
  end
end
