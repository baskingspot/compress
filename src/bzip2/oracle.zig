//! Command-line harness behind `just bzip2-oracle`, which cross-checks this
//! encoder and decoder against python3's `bz2` (libbz2 1.0.8), the `bzip2`
//! CLI, and Go's `compress/bzip2`; `scripts/bzip2_oracle.py` drives it. It is
//! a test tool, not part of the codec: it reads whole files into an arena
//! allocator, which the codec itself never does.
//!
//! Usage:
//!   bzip2-oracle encode <input-file> <level> > out
//!   bzip2-oracle encode-stream <input-file> <level> > out
//!   bzip2-oracle decode <stream-file> <cap-bytes> > out
//!   bzip2-oracle decode-stream <stream-file> > out
//!
//! `encode` writes one stream at level 1..9 through `encode.compressBuffered`
//! with a target of `encode.maxCompressedLength(input.len)`; `encode-stream`
//! writes it through `Writer.streamAll` over a fixed input reader; `decode` writes
//! the decoded bytes of one stream (trailing bytes ignored, as
//! `decode.decompress` documents), capped at `cap-bytes`; `decode-stream`
//! decodes every concatenated stream through `Reader.streamAll` and writes
//! the concatenation. Exit 1 on a codec error, with the error name on
//! stderr.

const std = @import("std");
const print = std.debug.print;
const Io = std.Io;

const bzip2 = @import("compress").bzip2;

/// Cap on the stream file the harness will read into memory.
const max_stream_len = 1 << 30;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) {
        print("usage: bzip2-oracle encode <input-file> <level> > out\n", .{});
        print("       bzip2-oracle encode-stream <input-file> <level> > out\n", .{});
        print("       bzip2-oracle decode <stream-file> <cap-bytes> > out\n", .{});
        print("       bzip2-oracle decode-stream <stream-file> > out\n", .{});
        return 1;
    }

    const file = try Io.Dir.cwd().openFile(io, args[2], .{
        .allow_directory = false,
        .follow_symlinks = true,
    });
    var read_buffer: [64 * 1024]u8 = undefined;
    var file_reader: Io.File.Reader = .init(file, io, &read_buffer);

    var write_buffer: [64 * 1024]u8 = undefined;
    var stdout_writer: Io.File.Writer = .init(.stdout(), io, &write_buffer);
    defer stdout_writer.interface.flush() catch {};

    if (std.mem.eql(u8, args[1], "encode")) {
        if (args.len != 4) {
            print("bzip2-oracle: encode needs <input-file> <level>\n", .{});
            return 1;
        }
        const level_number = std.fmt.parseInt(u8, args[3], 10) catch {
            print("bzip2-oracle: level must be 1..9, got '{s}'\n", .{args[3]});
            return 1;
        };
        const level = bzip2.encode.Level.fromInt(level_number) orelse {
            print("bzip2-oracle: level must be 1..9, got '{s}'\n", .{args[3]});
            return 1;
        };
        const source = try file_reader.interface.allocRemaining(
            arena,
            .limited(max_stream_len),
        );
        const cap = bzip2.encode.maxCompressedLength(source.len);
        const target = try arena.alloc(u8, cap);
        const buffer = try arena.create(bzip2.encode.Buffer);
        const n = bzip2.encode.compressBuffered(
            source,
            target,
            buffer,
            .{ .level = level },
        ) catch |err| {
            print("bzip2-oracle: {s}\n", .{@errorName(err)});
            return 1;
        };
        try stdout_writer.interface.writeAll(target[0..n]);
        return 0;
    }

    if (std.mem.eql(u8, args[1], "encode-stream")) {
        if (args.len != 4) {
            print("bzip2-oracle: encode-stream needs <input-file> <level>\n", .{});
            return 1;
        }
        const level_number = std.fmt.parseInt(u8, args[3], 10) catch {
            print("bzip2-oracle: level must be 1..9, got '{s}'\n", .{args[3]});
            return 1;
        };
        const level = bzip2.encode.Level.fromInt(level_number) orelse {
            print("bzip2-oracle: level must be 1..9, got '{s}'\n", .{args[3]});
            return 1;
        };
        const source = try file_reader.interface.allocRemaining(
            arena,
            .limited(max_stream_len),
        );
        const buffer = try arena.create(bzip2.Writer.Buffer);
        var in: Io.Reader = .fixed(source);
        _ = bzip2.Writer.streamAll(
            &in,
            &stdout_writer.interface,
            buffer,
            .{ .level = level },
        ) catch |err| {
            print("bzip2-oracle: {s}\n", .{@errorName(err)});
            return 1;
        };
        return 0;
    }

    if (std.mem.eql(u8, args[1], "decode")) {
        if (args.len != 4) {
            print("bzip2-oracle: decode needs <stream-file> <cap-bytes>\n", .{});
            return 1;
        }
        const cap = std.fmt.parseInt(usize, args[3], 10) catch {
            print("bzip2-oracle: cap must be a byte count, got '{s}'\n", .{args[3]});
            return 1;
        };
        const source = try file_reader.interface.allocRemaining(
            arena,
            .limited(max_stream_len),
        );
        const target = try arena.alloc(u8, cap);
        const n = bzip2.decode.decompress(source, target) catch |err| {
            print("bzip2-oracle: {s}\n", .{@errorName(err)});
            return 1;
        };
        try stdout_writer.interface.writeAll(target[0..n]);
        return 0;
    }

    if (std.mem.eql(u8, args[1], "decode-stream")) {
        if (args.len != 3) {
            print("bzip2-oracle: decode-stream needs <stream-file>\n", .{});
            return 1;
        }
        const source = try file_reader.interface.allocRemaining(
            arena,
            .limited(max_stream_len),
        );
        const buffer = try arena.create(bzip2.Reader.Buffer);
        var in: Io.Reader = .fixed(source);
        _ = bzip2.Reader.streamAll(&in, &stdout_writer.interface, buffer) catch |err| {
            print("bzip2-oracle: {s}\n", .{@errorName(err)});
            return 1;
        };
        return 0;
    }

    print("bzip2-oracle: unknown mode '{s}'\n", .{args[1]});
    return 1;
}
