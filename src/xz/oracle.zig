//! Command-line harness behind `just xz-oracle`, which cross-checks this
//! decoder against the reference xz CLI and Python's `lzma` module;
//! `scripts/xz_oracle.py` drives it. It is a test tool, not part of the
//! codec: it reads whole files into an arena allocator, which the codec
//! itself never does.
//!
//! Usage:
//!   xz-oracle decode <file> <cap-bytes> > out
//!   xz-oracle stream-one <file> <dict-cap-bytes> > out
//!   xz-oracle stream-all <file> <dict-cap-bytes> > out
//!
//! `decode` runs the one-shot `xz.decode.decompress` with a target of
//! `cap-bytes` (the decoded length cap); `stream-one` runs
//! `xz.Reader.streamOne` with a `Buffer(dict-cap-bytes)`; `stream-all` walks
//! concatenated Streams and Stream Padding with `xz.Reader.streamAll`. Exit 1
//! on a codec error, with the error name on stderr.

const std = @import("std");
const print = std.debug.print;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const xz = @import("compress").xz;

/// Cap on the input file the harness will read into memory.
const max_file_len = 1 << 30;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) {
        printUsage();
        return 1;
    }

    const mode = args[1];
    if (!std.mem.eql(u8, mode, "decode") and
        !std.mem.eql(u8, mode, "stream-one") and
        !std.mem.eql(u8, mode, "stream-all"))
    {
        print("xz-oracle: unknown mode '{s}'\n", .{mode});
        printUsage();
        return 1;
    }
    if (args.len != 4) {
        printUsage();
        return 1;
    }
    const arg = std.fmt.parseInt(usize, args[3], 10) catch {
        print("xz-oracle: '{s}' must be a byte count\n", .{args[3]});
        return 1;
    };

    const file = try Io.Dir.cwd().openFile(io, args[2], .{
        .allow_directory = false,
        .follow_symlinks = true,
    });
    var read_buffer: [64 * 1024]u8 = undefined;
    var file_reader: Io.File.Reader = .init(file, io, &read_buffer);
    const source = try file_reader.interface.allocRemaining(arena, .limited(max_file_len));

    var write_buffer: [64 * 1024]u8 = undefined;
    var stdout_writer: Io.File.Writer = .init(.stdout(), io, &write_buffer);
    defer stdout_writer.interface.flush() catch {};

    if (std.mem.eql(u8, mode, "decode")) {
        const target = try arena.alloc(u8, arg);
        const decoded = xz.decode.decompress(source, target) catch |err| {
            print("xz-oracle: {s}\n", .{@errorName(err)});
            return 1;
        };
        try stdout_writer.interface.writeAll(target[0..decoded]);
        return 0;
    }

    var out: Io.Writer.Allocating = .init(arena);
    var fixed_in: Io.Reader = .fixed(source);
    const all = std.mem.eql(u8, mode, "stream-all");
    runReader(arg, &fixed_in, &out.writer, arena, all) catch return 1;
    try stdout_writer.interface.writeAll(out.written());
    return 0;
}

fn printUsage() void {
    print("usage: xz-oracle decode <file> <cap-bytes> > out\n", .{});
    print("       xz-oracle stream-one <file> <dict-cap-bytes> > out\n", .{});
    print("       xz-oracle stream-all <file> <dict-cap-bytes> > out\n", .{});
}

/// Dispatch on the dictionary cap to one of the comptime `Buffer(dict_len)`
/// instantiations the oracle rows use, allocate it from the arena, and run
/// the requested pump. Reports the codec's error name and exits nonzero.
fn runReader(
    dict_cap: usize,
    in: *Io.Reader,
    out: *Io.Writer,
    arena: Allocator,
    all: bool,
) error{HarnessFailed}!void {
    switch (dict_cap) {
        4096 => return runReaderLen(4096, in, out, arena, all),
        65536 => return runReaderLen(65536, in, out, arena, all),
        1024 * 1024 => return runReaderLen(1024 * 1024, in, out, arena, all),
        8 * 1024 * 1024 => return runReaderLen(8 * 1024 * 1024, in, out, arena, all),
        64 * 1024 * 1024 => return runReaderLen(64 * 1024 * 1024, in, out, arena, all),
        else => {
            print("xz-oracle: unsupported dict cap {d}\n", .{dict_cap});
            return error.HarnessFailed;
        },
    }
}

fn runReaderLen(
    comptime dict_len: usize,
    in: *Io.Reader,
    out: *Io.Writer,
    arena: Allocator,
    all: bool,
) error{HarnessFailed}!void {
    const buffer = arena.create(xz.Reader.Buffer(dict_len)) catch {
        print("xz-oracle: out of memory for Buffer({d})\n", .{dict_len});
        return error.HarnessFailed;
    };
    if (all) {
        _ = xz.Reader.streamAll(dict_len, in, out, buffer) catch |err| {
            print("xz-oracle: {s}\n", .{@errorName(err)});
            return error.HarnessFailed;
        };
        return;
    }
    // Drive a `Reader` directly so the specific error (`r.err`) reaches
    // stderr, not just the interface's coarse `ReadFailed`.
    var r: xz.Reader = .init(dict_len, in, buffer);
    _ = r.reader.streamRemaining(out) catch |err| switch (err) {
        error.ReadFailed => print("xz-oracle: {s}\n", .{@errorName(r.err.?)}),
        error.WriteFailed => print("xz-oracle: WriteFailed\n", .{}),
    };
    if (r.err != null) return error.HarnessFailed;
}
