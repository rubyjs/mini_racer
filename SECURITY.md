# Security Policy

MiniRacer runs JavaScript **that you trust** inside your Ruby process. It isn't a
sandbox, and running untrusted code isn't a security boundary.

What we care about is things going wrong by accident: trusted code must not
crash the process, corrupt memory, hang or return the wrong data.

## Threat model

**Code has to be trusted.** Assume that a script can do anything your Ruby
process can. The same goes for snapshots, source maps, V8 flags and V8 engine
builds that you load. To run scripts written by your users, use
[QuickRacer](https://github.com/discourse/quick_racer).

**Data doesn't have to be.** For example, you can render your users' Markdown
with a library that you bundle. Pass the data as an argument to `Context#call`
or return it from an attached Ruby function. Don't put it into source code for
`eval`, which turns it into code.

## Vulnerabilities

It's a vulnerability if someone who controls only the data can harm an
application that runs trusted code. For example, if a value passed to `call`
can:

- corrupt memory or reveal its contents
- run as code
- make a call return data that belongs to another call, thread or context
- crash the process, or hang it in spite of a `timeout`

A way to tamper with our releases is one too, such as the gems, the prebuilt V8
engines or the CI that builds them.

Please [report these privately](#report-a-vulnerability).

## Bugs

We want to fix other accidents just as much. Open a
[public issue](https://github.com/rubyjs/mini_racer/issues) if nobody could
exploit the problem, for example:

- crashes, hangs, memory leaks or wrong results, including with threads, fibers
  and forks
- a `timeout`, `max_memory` or `Context#stop` that doesn't stop a runaway script

## Not vulnerabilities

- **Anything that takes a malicious script**, such as escaping V8, crashing the
  process, reading data from another context, or getting around `timeout` or
  `max_memory`. Those limits and separate contexts are guards against mistakes,
  not security boundaries. If ordinary code could run into the same problem,
  it's a bug.
- **What a script does with the Ruby functions that you attach.**
- **Malicious snapshots, source maps, V8 flags or engine builds.**
  `Snapshot.load` detects outdated and damaged snapshots, not malicious ones.
- **A V8 CVE on its own.** Nearly all of them take a malicious script. If
  untrusted data can trigger one through trusted code, report it.

## Report a vulnerability

Use [GitHub's private form](https://github.com/rubyjs/mini_racer/security/advisories/new).
If you aren't sure whether it's a vulnerability, report it there too. Include:

1. The versions of MiniRacer, V8 and Ruby, your platform, and whether you use
   `:single_threaded`. `MiniRacer::V8_VERSION` has the V8 version. Before 0.23.0,
   give the `libv8-node` version instead.
2. A short Ruby script that shows the problem with trusted code on the latest
   release.
3. What the attacker controls, and what they gain.

Reports made with AI tools or scanners are welcome if you've run the script
yourself and checked the result against this policy.

## Fixes

Fixes go into the next release. We don't backport them, so only the latest
version is supported. For vulnerabilities in a stable release, we also publish a
GitHub security advisory. We'll credit you in the [CHANGELOG](CHANGELOG) if you
like.

V8 fixes come with new MiniRacer releases too. Since 0.23.0, MiniRacer follows
the branch behind Chrome's Extended Stable channel, which
[can lack security fixes](https://chromium.googlesource.com/chromium/src/+/HEAD/docs/process/release_cycle.md)
that are complex or risky to backport.
