# frozen_string_literal: true

require "json"
require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "../resolver"

class V8ResolverTest < Minitest::Test
  S71, S72, SBAD, S160 = "1" * 40, "2" * 40, "9" * 40, "3" * 40
  S73 = "ac27cdef9f6b34eb0df0842974001cc4fcca4dbc"
  SB0 = "f24caf2b208024b2e2c6b5beb47d7bdb18803832"
  SB4 = "ad0155d108f066b65cc1a87105f33f7c9e10adc0"

  def hdr(a, b, c, d, cand: 0)
    s =
      "#define V8_MAJOR_VERSION #{a}\n#define V8_MINOR_VERSION #{b}\n" \
        "#define V8_BUILD_NUMBER #{c}\n#define V8_PATCH_LEVEL #{d}\n" \
        "#define V8_IS_CANDIDATE_VERSION #{cand}\n"
    [s].pack("m0")
  end

  def gj(o) = ")]}'\n#{JSON.generate(o)}"
  def r_u(r) = "#{V8Resolver::V8}/+#{r}?format=JSON"
  def h_u(s) = "#{V8Resolver::V8}/+/#{s}/include/v8-version.h?format=TEXT"
  def l_u(d, a) = "#{V8Resolver::V8}/+log/#{d}..#{a}?format=JSON&n=1"
  def d_u(c) =
    "#{V8Resolver::DASH}/fetch_releases?channel=#{c}&platform=Linux&num=1"
  def ref(r, s) = { r_u(r) => gj(r => { "value" => s }) }

  def dash(c, m, s)
    h = {
      "channel" => c,
      "platform" => "Linux",
      "milestone" => m,
      "version" => "#{m}.0.1.0",
      "hashes" => {
        "v8" => s
      }
    }
    JSON.generate([h])
  end

  def mk(rt)
    V8Resolver.new(http: ->(u) { rt.fetch(u) { raise V8Resolver::Error, u } })
  end

  def routes
    {
      d_u("Stable") => dash("Stable", 159, S73),
      d_u("Beta") => dash("Beta", 161, SB0),
      h_u(S73) => hdr(15, 9, 128, 73),
      h_u(S72) => hdr(15, 9, 128, 72),
      h_u(S71) => hdr(15, 9, 128, 71),
      h_u(SBAD) => hdr(15, 9, 999, 0),
      h_u(SB4) => hdr(16, 1, 169, 4),
      h_u(SB0) => hdr(16, 1, 169, 0),
      l_u(S73, S72) => gj("log" => []),
      l_u(S72, S71) => gj("log" => []),
      l_u(S73, SBAD) => gj("log" => [{ "commit" => SBAD }]),
      l_u(SB4, SB0) => gj("log" => [])
    }.merge(
      ref("refs/heads/stable", S73),
      ref("refs/branch-heads/15.9", S73),
      ref("refs/tags/15.9.128.73", S73),
      ref("refs/tags/15.9.128.72", S72),
      ref("refs/tags/15.9.999", SBAD),
      ref("refs/heads/beta", SB4),
      ref("refs/branch-heads/16.1", SB4),
      ref("refs/tags/16.1.169.4", SB4)
    )
  end

  def with_lock(v = "15.9.128.73", s = S73)
    Dir.mktmpdir do |dir|
      p = File.join(dir, "v8.lock")
      V8Resolver.write_lock(p, v, s) if v
      yield p
    end
  end

  def test_repository_lockfile_is_canonical
    path = File.expand_path("../../../v8.lock", __dir__)
    lock = V8Resolver.read_lock(path)
    with_lock(lock.fetch("version"), lock.fetch("commit")) do |written|
      assert_equal File.read(written), File.read(path)
    end
  end

  def test_bump_changed_unchanged_and_milestone
    r = mk(routes)
    with_lock("15.9.128.72", S72) do |p|
      assert_equal(true, r.update_lock(p)["changed"])
      lock = V8Resolver.read_lock(p)
      assert_equal({ "version" => "15.9.128.73", "commit" => S73 }, lock)
      assert_equal(false, r.update_lock(p)["changed"])
    end
    m160 = {
      d_u("Stable") => dash("Stable", 160, S160),
      h_u(S160) => hdr(16, 0, 100, 0)
    }.merge(
      ref("refs/heads/stable", S160),
      ref("refs/branch-heads/16.0", S160),
      ref("refs/tags/16.0.100", S160)
    )
    with_lock do |p|
      assert_equal(true, mk(m160).update_lock(p)["changed"])
      assert_equal("16.0.100", V8Resolver.read_lock(p)["version"])
    end
  end

  def test_exact_version_and_beta
    rt = routes.merge(d_u("Stable") => dash("Stable", 159, S71))
    with_lock("15.9.128.71", S71) do |p|
      res = mk(rt).update_lock(p, version: "15.9.128.72")
      assert_equal(true, res["changed"])
      assert_equal("15.9.128.72", V8Resolver.read_lock(p)["version"])
    end
    with_lock do |p|
      res = mk(routes).update_lock(p, channel: "beta")
      assert_equal(true, res["changed"])
      lock = V8Resolver.read_lock(p)
      assert_equal({ "version" => "16.1.169.4", "commit" => SB4 }, lock)
    end
  end

  def test_fail_closed_and_cli
    bad = [
      routes.merge(ref("refs/heads/stable", S72)),
      routes.merge(h_u(S73) => hdr(15, 9, 128, 73, cand: 1)),
      routes.merge(ref("refs/tags/15.9.128.73", S72))
    ]
    bad.each { |rt| assert_raises(V8Resolver::Error) { mk(rt).resolve } }
    rt_s = routes.merge(l_u(SB4, SB0) => gj("log" => [{ "commit" => SB0 }]))
    assert_raises(V8Resolver::Error) { mk(rt_s).resolve(channel: "beta") }
    r = mk(routes)
    %w[15.9.999 15.9.128.0 15.9.128.73;id].each do |v|
      assert_raises(V8Resolver::Error) { r.resolve(version: v) }
    end
    assert_raises(V8Resolver::Error) { V8Resolver.http_get("http://a.test/x") }
    %w[15.9.128.74 15.9.128.73 15.9.128.72].each do |v|
      with_lock(v, SBAD) do |p|
        assert_raises(V8Resolver::Error) { r.update_lock(p) }
      end
    end
    with_lock(nil) do |p|
      File.write(
        p,
        JSON.generate("version" => "15.9.128.73", "commit" => S73, "x" => 1)
      )
      assert_raises(V8Resolver::Error) { V8Resolver.read_lock(p) }
    end
    bin = File.expand_path("../../../bin/v8", __dir__)
    _, err, st = Open3.capture3(RbConfig.ruby, bin, "bogus")
    assert_equal(2, st.exitstatus)
    assert_includes(err, "Usage:")
  end
end
