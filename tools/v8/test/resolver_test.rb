# frozen_string_literal: true

require "json"
require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "../resolver"

class V8ResolverTest < Minitest::Test
  S111, S112, SBAD, S160 = "1" * 40, "2" * 40, "9" * 40, "3" * 40
  S113 = "4d0da82b9233131707db95a3a965a30e653f2688"
  S114 = "4" * 40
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
  def d_u(c, q = "platform=Mac&num=10") =
    "#{V8Resolver::DASH}/fetch_releases?channel=#{c}&#{q}"
  def beta_u = d_u("Beta", "platform=Linux&num=1")
  def ref(r, s) = { r_u(r) => gj(r => { "value" => s }) }

  def dash(c, platform, *releases)
    JSON.generate(
      releases.map do |m, s|
        {
          "channel" => c,
          "platform" => platform,
          "milestone" => m,
          "version" => "#{m}.0.1.0",
          "hashes" => {
            "v8" => s
          }
        }
      end
    )
  end

  def extended(*releases) = dash("Extended", "Mac", *releases)

  def mk(rt)
    V8Resolver.new(http: ->(u) { rt.fetch(u) { raise V8Resolver::Error, u } })
  end

  def routes
    {
      d_u("Extended") => extended([156, S113]),
      beta_u => dash("Beta", "Linux", [161, SB0]),
      h_u(S113) => hdr(15, 6, 75, 113),
      h_u(S112) => hdr(15, 6, 75, 112),
      h_u(S111) => hdr(15, 6, 75, 111),
      h_u(SBAD) => hdr(15, 6, 999, 0),
      h_u(SB4) => hdr(16, 1, 169, 4),
      h_u(SB0) => hdr(16, 1, 169, 0),
      l_u(S113, S112) => gj("log" => []),
      l_u(S112, S111) => gj("log" => []),
      l_u(S113, SBAD) => gj("log" => [{ "commit" => SBAD }]),
      l_u(SB4, SB0) => gj("log" => [])
    }.merge(
      ref("refs/heads/extended", S113),
      ref("refs/branch-heads/15.6", S113),
      ref("refs/tags/15.6.75.113", S113),
      ref("refs/tags/15.6.75.112", S112),
      ref("refs/tags/15.6.999", SBAD),
      ref("refs/heads/beta", SB4),
      ref("refs/branch-heads/16.1", SB4),
      ref("refs/tags/16.1.169.4", SB4)
    )
  end

  def with_lock(v = "15.6.75.113", s = S113)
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
    with_lock("15.6.75.112", S112) do |p|
      assert_equal(true, r.update_lock(p)["changed"])
      lock = V8Resolver.read_lock(p)
      assert_equal({ "version" => "15.6.75.113", "commit" => S113 }, lock)
      assert_equal(false, r.update_lock(p)["changed"])
    end
    m160 = {
      d_u("Extended") => extended([160, S160], [156, S113]),
      h_u(S160) => hdr(16, 0, 100, 0)
    }.merge(
      ref("refs/heads/extended", S160),
      ref("refs/branch-heads/16.0", S160),
      ref("refs/tags/16.0.100", S160)
    )
    with_lock do |p|
      assert_equal(true, mk(m160).update_lock(p)["changed"])
      assert_equal("16.0.100", V8Resolver.read_lock(p)["version"])
    end
  end

  def test_extended_ignores_early_releases_of_the_next_milestone
    dash = extended([160, S160], [156, S112], [160, S160], [156, S111])
    res = mk(routes.merge(d_u("Extended") => dash)).resolve
    assert_equal("15.6.75.113", res["version"])
    assert_equal(S113, res["commit"])
  end

  def test_waits_for_a_patch_that_is_only_on_the_branch
    ahead = ref("refs/branch-heads/15.6", S114)
    ahead[l_u(S114, S113)] = gj("log" => [])
    with_lock do |p|
      res = mk(routes.merge(ahead)).update_lock(p)
      assert_equal(false, res["changed"])
      assert_equal("15.6.75.113", res["version"])
    end
  end

  def test_rejects_a_channel_off_its_branch_or_behind_chrome
    diverged = ref("refs/branch-heads/15.6", S114)
    diverged[l_u(S114, S113)] = gj("log" => [{ "commit" => S113 }])
    behind = ref("refs/heads/extended", S112)
    behind[l_u(S112, S113)] = gj("log" => [{ "commit" => S113 }])
    {
      diverged => "Channel/branch mismatch",
      behind => "Shipped V8 not in history"
    }.each do |rt, message|
      err = assert_raises(V8Resolver::Error) { mk(routes.merge(rt)).resolve }
      assert_equal(message, err.message)
    end
  end

  def test_exact_version_and_beta
    rt = routes.merge(d_u("Extended") => extended([156, S111]))
    with_lock("15.6.75.111", S111) do |p|
      res = mk(rt).update_lock(p, version: "15.6.75.112")
      assert_equal(true, res["changed"])
      assert_equal("15.6.75.112", V8Resolver.read_lock(p)["version"])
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
      routes.merge(h_u(S113) => hdr(15, 6, 75, 113, cand: 1)),
      routes.merge(ref("refs/tags/15.6.75.113", S112)),
      routes.merge(d_u("Extended") => extended([160, S160])),
      routes.merge(d_u("Extended") => extended),
      routes.merge(d_u("Extended") => extended([156, S113], [156, "bad"]))
    ]
    bad.each { |rt| assert_raises(V8Resolver::Error) { mk(rt).resolve } }
    err =
      assert_raises(V8Resolver::Error) { mk(routes).resolve(channel: "stable") }
    assert_includes(err.message, "Bad channel")
    rt_s = routes.merge(l_u(SB4, SB0) => gj("log" => [{ "commit" => SB0 }]))
    assert_raises(V8Resolver::Error) { mk(rt_s).resolve(channel: "beta") }
    r = mk(routes)
    %w[15.6.999 15.6.75.0 15.6.75.113;id].each do |v|
      assert_raises(V8Resolver::Error) { r.resolve(version: v) }
    end
    assert_raises(V8Resolver::Error) { V8Resolver.http_get("http://a.test/x") }
    %w[15.6.75.114 15.6.75.113 15.6.75.112].each do |v|
      with_lock(v, SBAD) do |p|
        assert_raises(V8Resolver::Error) { r.update_lock(p) }
      end
    end
    with_lock(nil) do |p|
      File.write(
        p,
        JSON.generate("version" => "15.6.75.113", "commit" => S113, "x" => 1)
      )
      assert_raises(V8Resolver::Error) { V8Resolver.read_lock(p) }
    end
    bin = File.expand_path("../../../bin/v8", __dir__)
    _, err, st = Open3.capture3(RbConfig.ruby, bin, "bogus")
    assert_equal(2, st.exitstatus)
    assert_includes(err, "Usage:")
  end
end
