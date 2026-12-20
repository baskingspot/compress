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
//!   xz-oracle encode <file> <level> <check> > out
//!
//! `decode` runs the one-shot `xz.decode.decompress` with a target of
//! `cap-bytes` (the decoded length cap); `stream-one` runs
//! `xz.Reader.streamOne` with a `Buffer(dict-cap-bytes)`; `stream-all` walks
//! concatenated Streams and Stream Padding with `xz.Reader.streamAll`;
//! `encode` runs the one-shot `xz.encode.compressBuffered` at level 0..3
//! with check none, crc32, crc64, or sha256. Exit 1 on a codec error, with
//! the error name on stderr.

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
    const encoding = std.mem.eql(u8, mode, "encode");
    if (!encoding and
        !std.mem.eql(u8, mode, "decode") and
        !std.mem.eql(u8, mode, "stream-one") and
        !std.mem.eql(u8, mode, "stream-all"))
    {
        print("xz-oracle: unknown mode '{s}'\n", .{mode});
        printUsage();
        return 1;
    }
    if ((encoding and args.len != 5) or (!encoding and args.len != 4)) {
        printUsage();
        return 1;
    }
    var arg: usize = 0;
    if (!encoding) {
        arg = std.fmt.parseInt(usize, args[3], 10) catch {
            print("xz-oracle: '{s}' must be a byte count\n", .{args[3]});
            return 1;
        };
    }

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

    if (encoding) {
        const level_number = std.fmt.parseInt(u8, args[3], 10) catch {
            print("xz-oracle: '{s}' must be a level 0-3\n", .{args[3]});
            return 1;
        };
        const level = xz.encode.Level.fromInt(level_number) orelse {
            print("xz-oracle: level {d} is not implemented\n", .{level_number});
            return 1;
        };
        const kind = parseCheck(args[4]) orelse {
            print("xz-oracle: unknown check '{s}'\n", .{args[4]});
            return 1;
        };
        const encoded = encodeStream(level, kind, source, arena) catch |err| {
            print("xz-oracle: {s}\n", .{@errorName(err)});
            return 1;
        };
        try stdout_writer.interface.writeAll(encoded);
        return 0;
    }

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

fn parseCheck(text: []const u8) ?xz.encode.Check {
    if (std.mem.eql(u8, text, "none")) return .none;
    if (std.mem.eql(u8, text, "crc32")) return .crc32;
    if (std.mem.eql(u8, text, "crc64")) return .crc64;
    if (std.mem.eql(u8, text, "sha256")) return .sha256;
    return null;
}

fn encodeStream(
    level: xz.encode.Level,
    kind: xz.encode.Check,
    source: []const u8,
    arena: Allocator,
) ![]const u8 {
    return switch (level) {
        .@"0" => encodeLevel(.@"0", kind, source, arena),
        .@"1" => encodeLevel(.@"1", kind, source, arena),
        .@"2" => encodeLevel(.@"2", kind, source, arena),
        .@"3" => encodeLevel(.@"3", kind, source, arena),
    };
}

fn encodeLevel(
    comptime level: xz.encode.Level,
    kind: xz.encode.Check,
    source: []const u8,
    arena: Allocator,
) ![]const u8 {
    const dict_len = comptime level.dictionarySize();
    const buffer = try arena.create(xz.encode.Buffer(dict_len));
    const target = try arena.alloc(u8, xz.encode.maxCompressedLength(source.len));
    const n = try xz.encode.compressBuffered(dict_len, source, target, buffer, .{
        .level = level,
        .check = kind,
    });
    return target[0..n];
}

fn printUsage() void {
    print("usage: xz-oracle decode <file> <cap-bytes> > out\n", .{});
    print("       xz-oracle stream-one <file> <dict-cap-bytes> > out\n", .{});
    print("       xz-oracle stream-all <file> <dict-cap-bytes> > out\n", .{});
    print("       xz-oracle encode <file> <level> <check> > out\n", .{});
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
