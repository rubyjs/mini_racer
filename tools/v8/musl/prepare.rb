# frozen_string_literal: true

require "open3"

module V8MuslPrepare
  PATCHES = [
    %w[build patches/build.patch],
    %w[buildtools patches/buildtools.patch],
    %w[third_party/partition_alloc patches/partition_alloc.patch]
  ].freeze

  ARCH_MAP = { "x64" => "x86_64", "arm64" => "aarch64" }.freeze

  module_function

  def run(argv)
    if argv.length != 3
      abort "Usage: ruby #{$PROGRAM_NAME} PATH_TO_V8 x64|arm64 PATH_TO_SYSROOT"
    end

    v8_dir = File.expand_path(argv[0])
    cpu = argv[1]
    sysroot = File.expand_path(argv[2])

    alpine_arch = ARCH_MAP[cpu]
    unless alpine_arch
      abort "Unsupported musl target CPU: #{cpu} (expected x64 or arm64)"
    end

    validate_sysroot!(sysroot, alpine_arch)
    apply_patches!(v8_dir)
    puts gn_args(cpu, sysroot)
  end

  def validate_sysroot!(sysroot, alpine_arch)
    unless File.directory?(sysroot)
      abort "Musl sysroot directory not found: #{sysroot}"
    end
    if sysroot.match?(/["$\\\n\r]/)
      abort "Unsupported characters in musl sysroot path: #{sysroot}"
    end

    required = %W[
      usr/include/stdlib.h
      usr/include/linux/version.h
      usr/lib/crti.o
      usr/lib/crtn.o
      usr/lib/libc.so
      lib/ld-musl-#{alpine_arch}.so.1
    ]
    missing = []
    broken_symlinks = []
    required.each do |rel|
      path = File.join(sysroot, rel)
      if File.exist?(path)
        next
      elsif File.symlink?(path)
        broken_symlinks << "#{rel} -> #{File.readlink(path)}"
      else
        missing << rel
      end
    end

    gcc_dirs =
      Dir.glob(
        File.join(sysroot, "usr/lib/gcc/#{alpine_arch}-alpine-linux-musl/*")
      )
    gcc_ok =
      gcc_dirs.any? do |dir|
        %w[crtbegin.o crtbeginS.o crtendS.o libgcc.a].all? do |file|
          File.file?(File.join(dir, file))
        end
      end
    unless gcc_ok
      missing << "usr/lib/gcc/#{alpine_arch}-alpine-linux-musl/*/{crtbegin.o,crtbeginS.o,crtendS.o,libgcc.a}"
    end

    unless broken_symlinks.empty?
      abort(
        "Broken/absolute symlinks in musl sysroot (#{sysroot}): #{broken_symlinks.join(", ")}. " \
          "Convert absolute symlinks to relative symlinks when assembling the Alpine sysroot."
      )
    end

    return if missing.empty?

    abort "Incomplete Alpine #{alpine_arch} musl sysroot (#{sysroot}); missing: #{missing.join(", ")}"
  end

  def apply_patches!(v8_dir)
    PATCHES.each do |subdir, rel_patch|
      target_dir = File.join(v8_dir, subdir)
      unless File.directory?(target_dir)
        abort "Missing V8 subdirectory for musl patch: #{target_dir}"
      end

      patch_file = File.expand_path(rel_patch, __dir__)
      apply_patch!(target_dir, patch_file)
    end
  end

  def apply_patch!(target_dir, patch_file)
    base = %w[patch -p1 --fuzz=0 --batch --quiet --forward]

    _, _, rev_status =
      Open3.capture3(
        *base,
        "--reverse",
        "--dry-run",
        "-i",
        patch_file,
        chdir: target_dir
      )
    return if rev_status.success?

    stdout, stderr, check_status =
      Open3.capture3(*base, "--dry-run", "-i", patch_file, chdir: target_dir)
    unless check_status.success?
      abort(
        "Patch #{File.basename(patch_file)} failed dry-run against #{target_dir}:\n" \
          "#{stdout}#{stderr}"
      )
    end

    stdout, stderr, status =
      Open3.capture3(
        *base,
        "--no-backup-if-mismatch",
        "-i",
        patch_file,
        chdir: target_dir
      )
    return if status.success?

    abort(
      "Patch #{File.basename(patch_file)} failed to apply against #{target_dir}:\n" \
        "#{stdout}#{stderr}"
    )
  end

  def gn_args(cpu, sysroot)
    lines = [
      "use_musl = true",
      "use_glib = false",
      "treat_warnings_as_errors = false",
      "target_sysroot = \"#{sysroot}\""
    ]
    if cpu == "x64"
      glibc = "//build/toolchain/linux:clang_x64_glibc"
      lines << "host_toolchain = \"#{glibc}\""
      lines << "v8_snapshot_toolchain = \"#{glibc}\""
    end
    lines.join("\n")
  end
end

V8MuslPrepare.run(ARGV) if $PROGRAM_NAME == __FILE__
