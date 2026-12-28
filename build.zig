const std = @import("std");
const Build = std.Build;
const comptimePrint = std.fmt.comptimePrint;

/// The codecs with an example CLI (examples/<codec>.zig). xz's is
/// decode-only.
const example_codecs = [_][]const u8{
    "bzip2", "brotli", "snappy", "lz4", "flate", "gzip", "zlib", "zstd", "xz",
};

/// The codecs with a local bench (src/<codec>/bench.zig).
const bench_codecs = [_][]const u8{ "snappy", "lz4", "flate", "gzip", "zlib", "zstd", "brotli" };

/// The codecs with an oracle harness (src/<codec>/oracle.zig).
const oracle_codecs = [_][]const u8{
    "bzip2", "brotli", "flate", "gzip", "snappy", "lz4", "zlib", "zstd", "xz",
};

/// One binary fixture the golden data commits as base64 text: `path` is the
/// committed file, `name` the file name it decodes back to inside the
/// generated module, and `id` the generated root's pub const name. The
/// no-binary-files rule (`scripts/check_binary_files.py`, `just lint`) holds
/// the list and the files together: a new fixture lands in both.
const Fixture = struct { path: []const u8 };

const fixtures = [_]Fixture{
    .{ .path = "src/bzip2/testdata/fail-issue5747.bz2.base64" },
    .{ .path = "src/bzip2/testdata/max-tree-sels.bz2.base64" },
    .{ .path = "src/bzip2/testdata/pass-random1.bin.base64" },
    .{ .path = "src/bzip2/testdata/pass-random1.bz2.base64" },
    .{ .path = "src/bzip2/testdata/pass-random2.bin.base64" },
    .{ .path = "src/bzip2/testdata/pass-random2.bz2.base64" },
    .{ .path = "src/bzip2/testdata/pass-sawtooth.bz2.base64" },
    .{ .path = "src/bzip2/testdata/sample1.bz2.base64" },
    .{ .path = "src/bzip2/testdata/sample2.bz2.base64" },
    .{ .path = "src/bzip2/testdata/sample3.bz2.base64" },
    .{ .path = "src/bzip2/testdata/sample3.ref.base64" },
    .{ .path = "src/brotli/dictionary.bin.base64" },
    .{ .path = "src/brotli/encode_dict.bin.base64" },
    .{ .path = "src/brotli/encode_dict_lut.bin.base64" },
    .{ .path = "src/brotli/testdata/cli_golden_q0.br.base64" },
    .{ .path = "src/brotli/testdata/cli_golden_q1.br.base64" },
    .{ .path = "src/brotli/testdata/cli_golden_q2.br.base64" },
    .{ .path = "src/brotli/testdata/cli_golden_q2_records.br.base64" },
    .{ .path = "src/brotli/testdata/cli_golden_q3.br.base64" },
    .{ .path = "src/brotli/testdata/cli_golden_q4.br.base64" },
    .{ .path = "src/brotli/testdata/cli_golden_q5.br.base64" },
    .{ .path = "src/brotli/testdata/cli_golden_q6.br.base64" },
    .{ .path = "src/brotli/testdata/cli_golden_q7.br.base64" },
    .{ .path = "src/brotli/testdata/cli_golden_q8.br.base64" },
    .{ .path = "src/brotli/testdata/cli_golden_q9.br.base64" },
    .{ .path = "src/brotli/testdata/cli_golden_q10.br.base64" },
    .{ .path = "src/brotli/testdata/cli_golden_q11.br.base64" },
    .{ .path = "src/brotli/testdata/cli_golden_q4_anchor.br.base64" },
    .{ .path = "src/brotli/testdata/cli_golden_q5_anchor.br.base64" },
    .{ .path = "src/brotli/testdata/cli_golden_q9_anchor.br.base64" },
    .{ .path = "src/brotli/testdata/cli_golden_q10_anchor.br.base64" },
    .{ .path = "src/brotli/testdata/cli_golden_q11_anchor.br.base64" },
    .{ .path = "src/brotli/testdata/cli_golden_q9_w16.br.base64" },
    .{ .path = "src/flate/testdata/huffman-null-max.golden.base64" },
    .{ .path = "src/flate/testdata/huffman-null-max.in.base64" },
    .{ .path = "src/flate/testdata/huffman-pi.golden.base64" },
    .{ .path = "src/flate/testdata/huffman-rand-1k.golden.base64" },
    .{ .path = "src/flate/testdata/huffman-rand-1k.in.base64" },
    .{ .path = "src/flate/testdata/huffman-rand-limit.golden.base64" },
    .{ .path = "src/flate/testdata/huffman-rand-max.golden.base64" },
    .{ .path = "src/flate/testdata/huffman-rand-max.in.base64" },
    .{ .path = "src/flate/testdata/huffman-shifts.golden.base64" },
    .{ .path = "src/flate/testdata/huffman-text-shift.golden.base64" },
    .{ .path = "src/flate/testdata/huffman-text.golden.base64" },
    .{ .path = "src/flate/testdata/huffman-zero.golden.base64" },
    .{ .path = "src/lz4/testdata/frame-empty.lz4.base64" },
    .{ .path = "src/lz4/testdata/frame-multi-member.lz4.base64" },
    .{ .path = "src/lz4/testdata/frame-text-blockcrc.lz4.base64" },
    .{ .path = "src/lz4/testdata/frame-text-contentsize.lz4.base64" },
    .{ .path = "src/lz4/testdata/frame-text-default.lz4.base64" },
    .{ .path = "src/lz4/testdata/frame-text-hc9.lz4.base64" },
    .{ .path = "src/lz4/testdata/frame-text-linked-b4.lz4.base64" },
    .{ .path = "src/lz4/testdata/frame-text-nocrc.lz4.base64" },
    .{ .path = "src/zstd/testdata/dict-100.bin.base64" },
    .{ .path = "src/zstd/testdata/dict-big.zst.base64" },
    .{ .path = "src/zstd/testdata/dict-missing-symbols.bin.base64" },
    .{ .path = "src/zstd/testdata/dict-s00-noid.zst.base64" },
    .{ .path = "src/zstd/testdata/dict-s00.zst.base64" },
    .{ .path = "src/zstd/testdata/dict-s01-r100.zst.base64" },
    .{ .path = "src/zstd/testdata/dict-s01-raw.zst.base64" },
    .{ .path = "src/zstd/testdata/dict-trained.bin.base64" },
    .{ .path = "src/zstd/testdata/dict-zero-weight.bin.base64" },
    .{ .path = "src/zstd/testdata/dict-zw.zst.base64" },
    .{ .path = "src/zstd/testdata/encode13-words-65537.base64" },
    .{ .path = "src/zstd/testdata/encode14-words-65537.base64" },
    .{ .path = "src/zstd/testdata/encode15-words-65537.base64" },
    .{ .path = "src/zstd/testdata/encode16-words-65537.base64" },
    .{ .path = "src/zstd/testdata/encode17-words-65537.base64" },
    .{ .path = "src/zstd/testdata/encode18-words-65537.base64" },
    .{ .path = "src/zstd/testdata/encode19-words-65537.base64" },
    .{ .path = "src/xz/testdata/bad-0-backward_size.xz.base64" },
    .{ .path = "src/xz/testdata/bad-0-empty-truncated.xz.base64" },
    .{ .path = "src/xz/testdata/bad-0-footer_magic.xz.base64" },
    .{ .path = "src/xz/testdata/bad-0-header_magic.xz.base64" },
    .{ .path = "src/xz/testdata/bad-0-index-1.xz.base64" },
    .{ .path = "src/xz/testdata/bad-0-nonempty_index.xz.base64" },
    .{ .path = "src/xz/testdata/bad-0cat-alone.xz.base64" },
    .{ .path = "src/xz/testdata/bad-0cat-header_magic.xz.base64" },
    .{ .path = "src/xz/testdata/bad-0catpad-empty.xz.base64" },
    .{ .path = "src/xz/testdata/bad-0pad-empty.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-block_header-1.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-block_header-2.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-block_header-3.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-block_header-4.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-block_header-5.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-block_header-6.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-check-crc32-2.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-check-crc32.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-check-crc64.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-check-sha256.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-index-huge-uncomp.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-lzma2-1.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-lzma2-10.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-lzma2-11.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-lzma2-2.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-lzma2-3.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-lzma2-4.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-lzma2-5.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-lzma2-6.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-lzma2-7.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-lzma2-8.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-lzma2-9.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-stream_flags-1.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-stream_flags-2.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-stream_flags-3.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-vli-1.xz.base64" },
    .{ .path = "src/xz/testdata/bad-1-vli-2.xz.base64" },
    .{ .path = "src/xz/testdata/bad-2-compressed_data_padding.xz.base64" },
    .{ .path = "src/xz/testdata/bad-2-index-1.xz.base64" },
    .{ .path = "src/xz/testdata/bad-2-index-2.xz.base64" },
    .{ .path = "src/xz/testdata/bad-2-index-3.xz.base64" },
    .{ .path = "src/xz/testdata/bad-2-index-4.xz.base64" },
    .{ .path = "src/xz/testdata/bad-2-index-5.xz.base64" },
    .{ .path = "src/xz/testdata/bad-3-index-uncomp-overflow.xz.base64" },
    .{ .path = "src/xz/testdata/good-0-empty.xz.base64" },
    .{ .path = "src/xz/testdata/good-0cat-empty.xz.base64" },
    .{ .path = "src/xz/testdata/good-0catpad-empty.xz.base64" },
    .{ .path = "src/xz/testdata/good-0pad-empty.xz.base64" },
    .{ .path = "src/xz/testdata/good-1-3delta-lzma2.xz.base64" },
    .{ .path = "src/xz/testdata/good-1-arm64-lzma2-1.xz.base64" },
    .{ .path = "src/xz/testdata/good-1-arm64-lzma2-2.xz.base64" },
    .{ .path = "src/xz/testdata/good-1-block_header-1.xz.base64" },
    .{ .path = "src/xz/testdata/good-1-block_header-2.xz.base64" },
    .{ .path = "src/xz/testdata/good-1-block_header-3.xz.base64" },
    .{ .path = "src/xz/testdata/good-1-check-crc32.xz.base64" },
    .{ .path = "src/xz/testdata/good-1-check-crc64.xz.base64" },
    .{ .path = "src/xz/testdata/good-1-check-none.xz.base64" },
    .{ .path = "src/xz/testdata/good-1-check-sha256.xz.base64" },
    .{ .path = "src/xz/testdata/good-1-empty-bcj-lzma2.xz.base64" },
    .{ .path = "src/xz/testdata/good-1-lzma2-1.xz.base64" },
    .{ .path = "src/xz/testdata/good-1-lzma2-2.xz.base64" },
    .{ .path = "src/xz/testdata/good-1-lzma2-3.xz.base64" },
    .{ .path = "src/xz/testdata/good-1-lzma2-4.xz.base64" },
    .{ .path = "src/xz/testdata/good-1-lzma2-5.xz.base64" },
    .{ .path = "src/xz/testdata/good-2-lzma2.xz.base64" },
    .{ .path = "src/xz/testdata/unsupported-block_header.xz.base64" },
    .{ .path = "src/xz/testdata/unsupported-check.xz.base64" },
    .{ .path = "src/xz/testdata/unsupported-filter_flags-1.xz.base64" },
    .{ .path = "src/xz/testdata/unsupported-filter_flags-2.xz.base64" },
    .{ .path = "src/xz/testdata/unsupported-filter_flags-3.xz.base64" },
};

/// Decodes the committed base64 fixtures and serves the bytes as one
/// anonymous module, `fixtures`: a generated root with one pub const per
/// fixture, each an `@embedFile` of the decoded bytes beside it. The decode
/// runs here, once per build graph — a per-target comptime decode cost twenty
/// minutes on `just check-baseline` (six targets re-evaluating it), while
/// this is milliseconds of native code.
/// The fixture's file name inside the generated module directory: the
/// path's base name minus the `.base64` suffix.
fn fixtureName(comptime path: []const u8) []const u8 {
    @setEvalBranchQuota(100_000);
    const base = std.Io.Dir.path.basename(path);
    return base[0 .. base.len - ".base64".len];
}

/// The generated root's pub const name for the fixture: dashes and dots to
/// underscores.
fn fixtureId(comptime name: []const u8) []const u8 {
    comptime {
        var id: [name.len]u8 = undefined;
        for (name, 0..) |c, i| id[i] = if (c == '-' or c == '.') '_' else c;
        const final = id;
        return &final;
    }
}

fn addFixtures(b: *Build) *Build.Module {
    const wf = b.addWriteFiles();
    var root_src: []const u8 =
        "//! Generated by build.zig from the committed .base64 fixtures.\n" ++
        "//! The no-binary-files rule (`scripts/check_binary_files.py`) holds\n" ++
        "//! the committed list and these decoded bytes together.\n";
    inline for (fixtures) |fx| {
        const name = comptime fixtureName(fx.path);
        const id = comptime fixtureId(name);
        const text = @embedFile(fx.path);
        const decoder = std.base64.standard.decoderWithIgnore("\n");
        const bytes = b.allocator.alloc(u8, decoder.calcSizeUpperBound(text.len)) catch
            @panic("OOM");
        const len = decoder.decode(bytes, text) catch
            std.debug.panic("fixture {s} does not decode", .{fx.path});
        _ = wf.add(name, bytes[0..len]);
        root_src = b.allocator.print(
            "{s}pub const {s} = @embedFile(\"{s}\");\n",
            .{ root_src, id, name },
        ) catch @panic("OOM");
    }
    return b.createModule(.{
        .root_source_file = wf.add("root.zig", root_src),
    });
}

pub fn build(b: *Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // fastmem: the copy and fill primitive every codec uses (`fastmem.copy`,
    // `fastmem.move`, `fastmem.set`).
    const fastmem_dep = b.dependency("fastmem", .{
        .target = target,
        .optimize = optimize,
    });
    const fastmem_mod = fastmem_dep.module("fastmem");

    // One module, `compress`, rooted at src/root.zig. Codecs are
    // namespaces under it (`compress.snappy`, `compress.flate`). The shared
    // code in `src/internal/` is reached by relative import: it is not a
    // module and is not re-exported.
    const compress_mod = b.addModule("compress", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    compress_mod.addImport("fastmem", fastmem_mod);

    // The decoded binary fixtures (the committed .base64 files): see
    // `addFixtures` below.
    const fixtures_mod = addFixtures(b);
    compress_mod.addImport("fixtures", fixtures_mod);

    // Dependency consumers need only the exported module. Stopping here also
    // keeps the test runner and benchmark package out of a consumer's cache.
    if (b.pkg_hash.len != 0) return;

    // `--fuzz` test runs need the default test runner (the server protocol
    // that testingx's `.mode = .simple` skips), so testingx is only used for
    // normal test runs.
    const fuzz_mode =
        b.option(bool, "fuzz", "Enable fuzzing (uses the default test runner)") orelse false;

    // testingx: plain-text test runner and benchmark harness. Lazy — only
    // fetched when a development step is built, not when consumers use
    // compress as a library dependency.
    const testingx_dep = b.dependencyLazy("testingx", .{
        // testingx declares no `optimize` option; the module is compiled at
        // the optimize mode of whatever artifact imports it.
        .target = target,
    }) catch null;
    const test_runner: ?Build.Step.Compile.TestRunner =
        if (fuzz_mode or target.result.cpu.arch == .wasm32)
            // Fuzz runs need the built-in runner's server protocol. wasm32-wasi
            // baseline has no atomics for the runner's watchdog futex, and the
            // cross-target gate only compiles there.
            null
        else if (testingx_dep) |dep|
            .{ .path = dep.path("src/runner.zig"), .mode = .simple }
        else
            null;
    const test_step = b.step("test", "Run unit tests");

    // Example CLIs, one per codec (examples/), sharing examples/cli.zig. Run:
    //   zig build example-snappy -- encode README.md > out
    const cli_mod = b.createModule(.{
        .root_source_file = b.path("examples/cli.zig"),
        .target = target,
        .optimize = optimize,
    });

    inline for (example_codecs) |name| {
        const mod = b.createModule(.{
            .root_source_file = b.path(comptimePrint("examples/{s}.zig", .{name})),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "cli", .module = cli_mod },
                .{ .name = "compress", .module = compress_mod },
            },
        });
        const exe = b.addExecutable(.{
            .name = name,
            .root_module = mod,
        });
        const run = b.addRunArtifact(exe);
        run.has_side_effects = true;
        run.addPassthruArgs();
        const step = b.step(
            comptimePrint("example-{s}", .{name}),
            comptimePrint("Run the {s} example CLI (encode|decode [FILE|-])", .{name}),
        );
        step.dependOn(&run.step);
        const example_tests = b.addTest(.{
            .root_module = mod,
            .test_runner = test_runner,
        });
        const run_example_tests = b.addRunArtifact(example_tests);
        run_example_tests.has_side_effects = true;
        test_step.dependOn(&run_example_tests.step);
    }

    inline for (oracle_codecs) |name| {
        // The brotli lane encodes the q4-q9 matrix, whose setup tables reach
        // 32 MiB; building its harness safe keeps the lane's runtime bounded.
        const oracle_optimize: std.lang.OptimizeMode =
            if (std.mem.eql(u8, name, "brotli")) .safe else optimize;
        const mod = b.createModule(.{
            .root_source_file = b.path(comptimePrint("src/{s}/oracle.zig", .{name})),
            .target = target,
            .optimize = oracle_optimize,
            .imports = &.{
                .{ .name = "compress", .module = compress_mod },
            },
        });
        const exe = b.addExecutable(.{
            .name = comptimePrint("{s}-oracle", .{name}),
            .root_module = mod,
        });
        const install = b.addInstallArtifact(exe, .{});
        const step = b.step(
            comptimePrint("{s}-oracle-harness", .{name}),
            comptimePrint(
                "Install the {s} oracle-lane harness (zig-out/bin/{s}-oracle)",
                .{ name, name },
            ),
        );
        step.dependOn(&install.step);
    }

    // Unit tests: one test executable over the one module, covering every
    // codec's tests and the barrel's own. testingx still reports each test by
    // name.
    const compress_tests = b.addTest(.{
        .root_module = compress_mod,
        .test_runner = test_runner,
    });
    const run_compress_tests = b.addRunArtifact(compress_tests);
    run_compress_tests.has_side_effects = true; // always run tests, don't cache
    test_step.dependOn(&run_compress_tests.step);

    // The guide's examples (docs/examples) are real programs against the
    // public module, tested with everything else: a guide page cannot show
    // code that does not build.
    const examples_mod = b.createModule(.{
        .root_source_file = b.path("docs/examples/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "compress", .module = compress_mod }},
    });
    const example_tests = b.addTest(.{ .root_module = examples_mod });
    test_step.dependOn(&b.addRunArtifact(example_tests).step);

    // Compile-only gate: compiles the module's test binary without running
    // it, for cross-target checks (the portable fallbacks only compile on
    // non-native targets):
    //   zig build check -Dtarget=x86_64-linux
    const check_step = b.step("check", "Compile the tests without running (cross-target gate)");
    check_step.dependOn(&compress_tests.step);

    // Compile an analysis root whose exports call the public entry points.
    // Referencing compress_mod alone leaves every function body unanalyzed.
    const check_lib_mod = b.createModule(.{
        .root_source_file = b.path("src/check_lib.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "compress", .module = compress_mod }},
    });
    const check_lib = b.addObject(.{
        .name = "compress",
        .root_module = check_lib_mod,
    });
    const check_lib_step = b.step(
        "check-lib",
        "Compile the library module as an object (weekly cross-target gate)",
    );
    // Depend on the emitted file. The compile step alone passes -fno-emit-bin.
    const install_check_lib = b.addInstallFileWithDir(
        check_lib.getEmittedBin(),
        .{ .custom = "check-lib" },
        "compress.o",
    );
    check_lib_step.dependOn(&install_check_lib.step);

    // The README samples: scripts/check_readme_fences.py writes every ```zig
    // fence in the READMEs into zig-out/readme-fences/ as a compilation unit,
    // and this compiles them. The script owns the extraction and runs this
    // step; `just lint` runs the script, so a sample cannot rot. Compiled, not
    // run: a fence's bodies are analyzed through a probe that calls them with
    // undefined arguments.
    const readme_fences_mod = b.createModule(.{
        .root_source_file = b.path("zig-out/readme-fences/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "compress", .module = compress_mod }},
    });
    const readme_fences = b.addTest(.{ .root_module = readme_fences_mod });
    const readme_fences_step = b.step(
        "check-readme-fences",
        "Type-check the README samples (scripts/check_readme_fences.py writes them)",
    );
    readme_fences_step.dependOn(&readme_fences.step);

    // The benchmark driver for the bench/ harness (bench/README.md): one
    // binary with the compress one-shot rows and the std.compress rows,
    // cross-built per EC2 target by the harness and uploaded to the boxes.
    // `-Drev` stamps the measured revision into the meta record.
    const rev =
        b.option([]const u8, "rev", "Revision label for the fleet bench driver") orelse "dev";
    const fleet_options = b.addOptions();
    fleet_options.addOption([]const u8, "rev", rev);
    const fleet_bench_mod = b.createModule(.{
        .root_source_file = b.path("bench/zig/bench_compress.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "compress", .module = compress_mod },
            .{ .name = "fastmem", .module = fastmem_mod },
        },
    });
    fleet_bench_mod.addOptions("build_options", fleet_options);
    const fleet_bench = b.addExecutable(.{
        .name = "bench-compress",
        .root_module = fleet_bench_mod,
    });
    const install_fleet_bench = b.addInstallArtifact(fleet_bench, .{});
    const fleet_bench_step = b.step(
        "fleet-bench",
        "Install the fleet benchmark driver (zig-out/bin/bench-compress)",
    );
    fleet_bench_step.dependOn(&install_fleet_bench.step);

    // The benchmark corpus generator (bench/README.md): deterministic,
    // byte-identical across hosts. It writes the gitignored bench/corpus-gen/
    // and verifies every file against the committed bench/corpus/SHA256SUMS.
    // Run from the repo root: `zig build corpus`.
    const corpus_mod = b.createModule(.{
        .root_source_file = b.path("bench/zig/corpus.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "compress", .module = compress_mod },
            .{ .name = "fastmem", .module = fastmem_mod },
        },
    });
    const corpus_tool = b.addExecutable(.{
        .name = "corpus",
        .root_module = corpus_mod,
    });
    const run_corpus = b.addRunArtifact(corpus_tool);
    run_corpus.has_side_effects = true;
    run_corpus.addPassthruArgs();
    const corpus_step = b.step(
        "corpus",
        "Generate + verify the fleet corpus (bench/corpus-gen/)",
    );
    corpus_step.dependOn(&run_corpus.step);

    // Competitor sources for the benchmark harness (bench/README.md): the C
    // arms build libdeflate, zlib-ng, google/snappy, zstd, brotli, lz4,
    // bzip2, and liblzma from release tarballs pinned by url+hash in
    // bench/build.zig.zon. The bench/ build root fetches them (zig's fetcher
    // verifies each hash) and installs the trees under
    // bench/zig-out/bench-src/<name>/ for the harness's zig-cc and cmake
    // builds. This step only delegates to that build root. The
    // dependencies stay out of this build graph on purpose: a
    // `b.dependencyLazy` call here would mark them needed at configure time,
    // and the build runner fetches every marked dependency on any invocation,
    // `zig build test` included. The call site triggers the fetch, not the
    // requested step.
    const bench_vendor_step = b.step(
        "bench-vendor",
        "Materialize the pinned bench competitor sources (bench/zig-out/bench-src/)",
    );
    const zig_exe: []const u8 = b.graph.zig_exe;
    const bench_vendor = b.addSystemCommand(&.{ zig_exe, "build", "bench-vendor" });
    bench_vendor.setCwd(b.path("bench"));
    // The pin lives in the bench package's manifest; without it as an input
    // the step is cached forever and a version bump keeps the old tree.
    bench_vendor.addFileInput(b.path("bench/build.zig.zon"));
    bench_vendor.addFileInput(b.path("bench/build.zig"));
    bench_vendor_step.dependOn(&bench_vendor.step);

    // The 32-bit probes (src/zstd/probe32.zig, src/brotli/probe32.zig): decode
    // inputs whose totals run past 2^32 on a usize=32 target, where a 32-bit
    // wrap is observable. Both are built for wasm32-wasi in safe mode (a
    // wrap panics) with an explicit 8 MiB stack (the codecs' scratch lives on
    // it), and `just check-32` runs them under wasmtime. They are correctness
    // checks, not benchmarks, so they sit outside the lazy benchmark block
    // below and never depend on the benchmark package.
    const probe32_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasi,
    });
    const probe32_step = b.step(
        "probe32",
        "Build the 32-bit proof probes (wasm32-wasi; run under wasmtime)",
    );
    inline for (.{ "zstd", "brotli" }) |name| {
        const probe32_mod = b.createModule(.{
            .root_source_file = b.path(comptimePrint("src/{s}/probe32.zig", .{name})),
            .target = probe32_target,
            .optimize = .safe,
        });
        probe32_mod.addImport("fastmem", fastmem_mod);
        probe32_mod.addImport("compress", compress_mod);
        const probe32_exe = b.addExecutable(.{
            .name = comptimePrint("{s}-probe32", .{name}),
            .root_module = probe32_mod,
        });
        probe32_exe.stack_size = 8 * 1024 * 1024;
        probe32_step.dependOn(&b.addInstallArtifact(probe32_exe, .{}).step);
    }

    // The browser demo: a freestanding wasm32 module over the one-shot APIs,
    // with fixed input and output regions. `just wasm-demo` serves it.
    const demo_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });
    const demo_mod = b.createModule(.{
        .root_source_file = b.path("demo/wasm.zig"),
        .target = demo_target,
        .optimize = .small,
        .imports = &.{
            .{ .name = "compress", .module = compress_mod },
        },
    });
    const demo_exe = b.addExecutable(.{
        .name = "compress-demo",
        .root_module = demo_mod,
    });
    demo_exe.entry = .disabled;
    demo_exe.rdynamic = true;
    demo_exe.stack_size = 4 * 1024 * 1024;
    const demo_step = b.step("wasm-demo", "Build the browser demo (wasm32-freestanding)");
    demo_step.dependOn(&b.addInstallFileWithDir(
        demo_exe.getEmittedBin(),
        .{ .custom = "demo" },
        "compress.wasm",
    ).step);
    demo_step.dependOn(&b.addInstallFileWithDir(
        b.path("demo/index.html"),
        .{ .custom = "demo" },
        "index.html",
    ).step);
    demo_step.dependOn(&b.addInstallFileWithDir(
        b.path("demo/app.js"),
        .{ .custom = "demo" },
        "app.js",
    ).step);

    // Benchmarks. testingx's addBench builds each codec suite as a fast
    // executable, and the codec modules get their own ReleaseFast copies:
    // a module keeps its own optimize mode, so the Debug `compress_mod` above
    // would otherwise make `just bench` measure Debug code. The dependency is
    // lazy in the zon: while it is unfetched,
    // b.lazyImport returns null and no bench step is defined. The call itself
    // still marks the dependency needed, and the build runner fetches every
    // marked lazy dependency on any invocation, so a cold cache's first
    // `zig build`, whatever the step, fetches testingx before this block runs
    // again.
    if (b.lazyImport(@This(), "testingx")) |testingx| {
        // The dependency is lazy in the zon, so it must come through
        // dependencyLazy. lazyImport already confirmed it is fetched, so
        // this call returns non-null.
        const bench_dep = (b.dependencyLazy("testingx", .{
            .target = target,
        }) catch null).?;
        const testingx_mod = bench_dep.module("testingx");

        const bench_step = b.step("bench", "Run codec benchmarks (fast)");

        const bench_fastmem_dep = b.dependency("fastmem", .{
            .target = target,
            .optimize = .ReleaseFast,
        });
        const bench_fastmem_mod = bench_fastmem_dep.module("fastmem");
        const bench_compress_mod = b.addModule("compress-bench", .{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = .ReleaseFast,
        });
        bench_compress_mod.addImport("fastmem", bench_fastmem_mod);
        bench_compress_mod.addImport("fixtures", fixtures_mod);

        // One suite per codec: src/<codec>/bench.zig declares benchmarkMain
        // and registers its own rows. The shared import set is compress +
        // fastmem. The brotli bench is decode-only (over the generated corpus
        // streams); see src/brotli/bench.zig.
        inline for (bench_codecs) |name| {
            const run_bench = testingx.addBench(b, .{
                .name = comptimePrint("bench-{s}", .{name}),
                .module = testingx_mod,
                .root_source_file = b.path(comptimePrint("src/{s}/bench.zig", .{name})),
                .imports = &.{
                    .{ .name = "compress", .module = bench_compress_mod },
                    .{ .name = "fastmem", .module = bench_fastmem_mod },
                },
            });
            run_bench.addPassthruArgs();
            bench_step.dependOn(&run_bench.step);
        }
    }
}
