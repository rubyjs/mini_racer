# Building and updating the private engine

`v8.lock` pins upstream V8. `engines.lock` maps each target to a tested build ID,
provenance and digests. While it's empty, there is no trusted prebuilt engine
yet. Do not add checksums from an untrusted PR or from the same server as a
download.

## Development

From a clone, `bin/setup` installs the bundle and runs `bundle exec rake compile`.
With a matching engine this only needs CRuby, Ruby headers, Bundler, Make and
a C compiler. You can also run the tasks separately:

```sh
bundle install
bundle exec rake compile test
bundle exec rake lint
bundle exec ruby -e 'Dir["tools/v8/test/*_test.rb"].sort.each { |f| require_relative f }'
```

The last two commands don't require V8. Changing Ruby versions, Ruby code,
tests, `mini_racer_extension.c` or `serde.c` doesn't change the engine ID.
Recompile the adapter after C or Ruby version changes. Edits to the C++
bridge, shared headers, `v8.lock` or the build recipe need a matching new
engine. `compile` never starts an upstream build.

### Reuse an engine

`compile` looks for `MINI_RACER_ENGINE_DIR` first, then a matching local build
under `.v8-build/engines/<platform>`. Otherwise, it downloads the matching
release and verifies it against `engines.lock`, reusing the verified files
under `lib/mini_racer/engine` on subsequent runs. A source gem install requires
explicit opt-in to that download (`MINI_RACER_DOWNLOAD_ENGINE=1`).

Without a matching lock, you can import a build from another checkout or a
trusted builder. **This is native code.** A local manifest verifies consistency,
not who built it. Don't use artifacts from untrusted PRs. The directory must
contain `manifest.json`, `NOTICE.txt` and `libmini_racer_v8.so` (Linux) or
`libmini_racer_v8.dylib` (macOS). The platform and engine ID must match this
checkout; the Ruby version used by the builder doesn't matter.

```sh
# From another checkout that has already run rake compile:
bin/setup --engine ../another-checkout/lib/mini_racer/engine
```

Alternatively, if you have a **trusted** Tests workflow run, download its
`engine-<platform>` artifact, not the gem or the entire V8 checkout. For
example, with the GitHub CLI authenticated and `RUN_ID` set to the run you
reviewed:

```sh
platform=$(ruby -r ./tools/v8/engine -e 'puts V8Build::Engine.local_platform')
dir=$(mktemp -d)
gh run download "$RUN_ID" --repo rubyjs/mini_racer --name "engine-$platform" --dir "$dir"
bin/setup --engine "$dir"
```

`--engine` caches the verified files under `.v8-build/engines/<platform>`;
you can remove the downloaded directory afterwards. For a one-off override,
use `MINI_RACER_ENGINE_DIR=/path/to/engine bundle exec rake compile`. For Docker,
use `docker build --build-context engine=/path/to/engine .` or omit the named
context to use a locked release.

### Build V8 locally

Only the explicit build path downloads the upstream checkout and toolchains,
runs V8's DEPS hooks, and invokes GN and `autoninja`. Use a glibc x86-64 Linux build
host with Git, Python 3, a C/C++ build environment and Chromium's Linux build
prerequisites, or a Mac with Xcode 26.3 and its command line tools (select it
with `DEVELOPER_DIR`). Allow tens of GB of disk space.

```sh
# First setup: installs the bundle, builds the engine, then compiles the adapter.
bin/setup --build-v8
# Subsequent C++ bridge edits:
bundle exec rake v8:build compile test
```

If setup or compilation fails, rerun `bundle exec rake v8:build` without
cleaning. It bootstraps the pinned tools, resyncs the existing checkout and
reuses build outputs. `bundle exec rake v8:clean` deliberately discards both
the checkout and the engine cache.

The build uses one job per available logical CPU by default. Set `V8_JOBS`
to a positive integer to override it, for example on a memory-limited host.

Set `V8_CC_WRAPPER=ccache` and `CCACHE_COMPILERCHECK=content` to keep compiled
files across `rake v8:clean`. The second setting matters because V8's clang gets
a new timestamp whenever it's unpacked. Turning the wrapper on or off recompiles
everything once.

The build uses `.v8-build/`, its own pinned `depot_tools`, V8's DEPS, bundled Clang, libc++,
Rust, embedded ICU data and embedded startup snapshot. For a specific target
run `ruby tools/v8/build.rb PLATFORM` using a name from `platforms.json`.
For Alpine targets, on the Linux builder:

```sh
platform=aarch64-linux-musl # or x86_64-linux-musl
export MINI_RACER_MUSL_SYSROOT="$PWD/.v8-build/sysroot-$platform"
tools/v8/musl/sysroot "$platform" "$MINI_RACER_MUSL_SYSROOT"
ruby tools/v8/build.rb "$platform"
```

The musl patches affect Chromium build configuration, libc++ and
PartitionAlloc, not V8 source. Keep the generator tools on glibc, including
for x64-to-x64 builds. Recheck the patches on every roll. Never substitute a
glibc engine, libc shim or `gcompat` for a real Alpine build.

The engine's only public symbol is `mini_racer_v8_get_api`. The adapter
loads it locally, exchanges versioned C tables and checks the runtime build
identity. Keep V8 initialization lazy. Bump the high half of `MINI_RACER_ENGINE_ABI_VERSION`
when changing this interface incompatibly. When V8's serialization format
changes, audit the lengths/tags in `serde.c` and the snapshot layout and
checksums in `mini_racer_v8.cc`; don't just bump the wire constant. Changing
Ruby code, the C adapter or the gem version does not change the engine key.

## CI and engine reuse

Open a PR (a draft is fine) to run the full matrix on a branch. Subsequent
pushes to the PR rerun it. The separate `push` trigger only watches `main`,
so opening a PR doesn't cause two builds per push. Each run shares one
engine per platform across all Ruby adapters and installed-gem tests.

* A matching `engines.lock` entry takes precedence. CI downloads the release
  files and verifies them against the committed checksums instead of compiling.
* Before promotion, `verify` and Beta runs cache just the finished library,
  manifest and notices using the exact platform build ID. Later pushes on the
  same PR wait for an in-progress build and reuse it if the ID is the same.
  A cache miss or eviction means a rebuild. An invalid cache hit fails verification;
  delete the affected Actions cache entry before retrying.
* Those rebuilds use ccache to reuse V8's compiled files from the platform's last
  build, so a bridge edit doesn't recompile V8's C++. A build that fails still saves
  what it compiled. The first build of a V8 version compiles everything, once on the
  PR and again on `main`. GitHub drops caches that nothing has read for 7 days,
  unless you raise the repository's cache retention setting.
* The ID includes the upstream pin, bridge, headers and recipe. A musl-only
  patch invalidates only musl. Ruby, adapter C, tests and gem version changes
  reuse the engine. PR caches are scoped to the PR, not shared back to `main`.
* Promotion builds (`refresh-engines` and promotion-enabled Extended Stable) never
  use verification caches or ccache. They build missing entries from reviewed inputs.
  `publish` requires all platforms locked. An Extended Stable check with promotion
  disabled runs as verification only if a new pin is found.

## Releasing

Push a new version to `main`, directly or by merging a PR:

1. Set it in `lib/mini_racer/version.rb`, such as `0.23.0.pre1` or `0.23.0`.
2. Give the top `CHANGELOG` entry that version and today's date. If V8 changed,
   mention its exact version.

CI releases any version on `main` that has no `vVERSION` tag yet, without asking for
an approval. It first builds and tests all seven gems. Only if everything passes does
it tag the commit and push them. If anything fails before that, fix it and push to
`main`: CI starts over with the same version. To stop a release, cancel its run
before the `publish` job starts.

RubyGems takes one gem at a time and never accepts a different file for the same
version. CI retries if RubyGems has problems halfway. If that isn't enough, choose
**Re-run failed jobs** to push the rest, or release a new version. If RubyGems took
none of the gems, CI removes the tag, so a fix can still go out as the same version.

If `engines.lock` doesn't cover every platform's current engine, CI first builds the
missing ones, which takes about 2 hours. It merges their checksums itself and starts
the release in a new run. A green `refresh-engines` run does **not** mean the gems
were published: check its `update` summary and the follow-up run's `publish` job.
Ruby and adapter C changes on `main` can reuse an in-flight engine build. Changing
V8, the bridge or the build recipe supersedes it. The next run releases the version
then on `main`, not intermediate versions. Wait for the tag and all seven gems before
bumping again if you need each prerelease to ship.

## Maintainers

* We follow Chrome's Extended Stable channel (`refs/heads/extended`): every
  fourth milestone, so a new V8 version every 8 weeks, with fixes in between.
  Chromium backports security fixes to that branch, but may skip complex or
  risky ones, and recommends Stable where security is the primary concern.
  Check V8 advisories against the pinned branch, not just for a newer version.
* `bin/v8 bump` validates Extended Stable against ChromiumDash, the branch,
  release tag, version header and ancestry and writes only `v8.lock`. It never
  moves to an older version. ChromiumDash has no Extended releases for Linux
  and lists early releases of the next milestone too, so the resolver uses the
  newest Mac release from the active branch. V8 adds patches to the branch before it
  moves `refs/heads/extended` to them, and the resolver waits for that. An optional
  exact version must be on the active branch and include the shipped revision.
  `bin/v8 beta` **replaces the local pin** for compatibility testing only;
  use a disposable checkout. Keep `engines.lock` generated, not hand-edited.
* The Tests workflow checks Extended Stable daily (no new pin means no builds) and
  exercises Beta weekly on x64 glibc and musl. `verify` tests the checkout, and on
  `main` it also releases a new version. `extended` checks for an update
  immediately. Locked targets are downloaded and verified. Changed targets build
  from upstream, once per target. `tools/v8/compile-adapters` (using digest-pinned
  `rake-compiler-dock` images) and `package.rb` assemble native gems. Installed
  tests run outside the checkout, including offline Linux smoke tests before
  installing build tools, and `audit` enforces the glibc 2.27 floor. `source`
  builds the generic gem with the generated lock and tests a local-engine
  installation.
* **Promotion is disabled by default.** Protect `main`, release tags, and
  both GitHub environments (`engines` and `rubygems`: main only). Enable
  Actions PR creation, configure RubyGems Trusted Publishing for `ci.yml` and
  the `rubygems` environment, and only then set repository variable
  `MINI_RACER_PROMOTION=enabled`. From then on, whoever can push to `main` can
  release. To change that, add required reviewers to `rubygems`.
* A release builds missing engines itself. To lock them earlier, after merging
  recipe/bridge changes, dispatch `refresh-engines` on reviewed `main`. On a green
  matrix, the protected update job publishes immutable `engine-<id>` assets,
  opens/refreshes `automation/v8` with the new checksums and merges it. Extended
  Stable rolls also update `v8.lock`, so a maintainer has to merge those. The matrix
  runs on the candidate bytes **before** the bot PR; bot pushes may not trigger new
  PR checks.
* Publishing requires six locked engines. The job tags the commit, pushes the same
  tested native files, confirms their registry SHA-256 values, then pushes `ruby`
  last. On partial failure rerun only the failed publication job with the original
  artifacts. Never overwrite an existing version.

Before the first stable gem release, qualify both Alpine architectures, macOS signing,
resource limits, glibc and macOS deployment floors, allocator preloads, and
third-party notices on the real outputs. Rehearse a second upstream bump and
an adapter-only release. If a platform blocks an urgent security fix, alert
maintainers immediately; don't silently downgrade, omit a platform, or publish
mixed V8 versions. The workflow deliberately requires all targets.
