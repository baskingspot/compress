//! Command-line harness behind `just zstd-oracle`, which cross-checks this
//! codec's encoder against the reference zstd CLI (v1.5.7) and
//! klauspost/compress; `scripts/zstd_oracle.py` drives it. It is a test
//! tool, not part of the codec: it reads whole files into an arena
//! allocator, which the codec itself never does.
//!
//! Usage:
//!   zstd-oracle encode-oneshot <input-file> [level] > frame
//!   zstd-oracle encode-stream <input-file> [level] > frame
//!   zstd-oracle encode-dict <input-file> <dict-file> [level] > frame
//!   zstd-oracle encode-raw-dict <input-file> <content-file> > frame
//!   zstd-oracle encode-stream-dict <input-file> <dict-file> > frame
//!   zstd-oracle decode <frame-file> <cap-bytes> > out
//!   zstd-oracle decode-stream <frame-file> > out
//!   zstd-oracle decode-dict <frame-file> <cap-bytes> <dict-file> > out
//!   zstd-oracle decode-raw <frame-file> <cap-bytes> <content-file> > out
//!
//! `encode-oneshot` writes `zstd.encode.compressAlloc`'s frame (the exact
//! Frame_Content_Size header, over the level-sized buffer allocated from the
//! arena); `encode-stream` writes `zstd.Writer.streamAllAlloc`'s frame (the
//! FCS-unknown header the CLI writes over a pipe, at the level's default
//! window). The optional `level` is the CLI's scale (1 by default; levels
//! 1-15 are implemented); `encode-stream` takes the class's default window
//! (`defaultWindowLog`).
//! `decode` writes the
//! decoded bytes of one frame, capped at `cap-bytes`; `decode-stream` decodes
//! the file through the streaming `Reader` pump (the example CLI's public
//! surface, without building the example); `decode-dict` is the same as
//! `decode` with a formatted dictionary (`§5`) parsed from the third file,
//! `decode-raw` with format-free content handed to `Dictionary.initRaw`.
//! Exit 1 on a codec error, with the error name on stderr.

const std = @import("std");
const print = std.debug.print;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const zstd = @import("compress").zstd;

/// Cap on the frame the harness will read into memory.
const max_frame_len = 1 << 30;
/// Cap on the uncompressed input the encoders will read.
const max_input_len = 1 << 30;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) {
        print("usage: zstd-oracle encode-oneshot <input-file> > frame\n", .{});
        print("       zstd-oracle encode-stream <input-file> > frame\n", .{});
        print("       zstd-oracle decode <frame-file> <cap-bytes> > out\n", .{});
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

    if (std.mem.eql(u8, args[1], "encode-dict") or
        std.mem.eql(u8, args[1], "encode-raw-dict") or
        std.mem.eql(u8, args[1], "encode-stream-dict"))
    {
        if (args.len != 4 and args.len != 5) {
            print("zstd-oracle: {s} needs <input-file> <dict-file> [level]\n", .{args[1]});
            return 1;
        }
        const level: zstd.encode.Level = if (args.len == 5) try parseLevel(args[4]) else .@"1";
        const dict_file = try Io.Dir.cwd().openFile(io, args[3], .{
            .allow_directory = false,
            .follow_symlinks = true,
        });
        var dict_buffer: [64 * 1024]u8 = undefined;
        var dict_reader: Io.File.Reader = .init(dict_file, io, &dict_buffer);
        const dict_source = try dict_reader.interface.allocRemaining(
            arena,
            .limited(max_input_len),
        );
        const dict = loadDictionary(
            arena,
            dict_source,
            std.mem.eql(u8, args[1], "encode-raw-dict"),
        ) catch return 1;
        const source = try file_reader.interface.allocRemaining(arena, .limited(max_input_len));
        if (!std.mem.eql(u8, args[1], "encode-stream-dict")) {
            const target = try arena.alloc(u8, zstd.encode.maxCompressedLength(source.len));
            const frame_len = zstd.encode.compressAlloc(arena, source, target, .{
                .level = level,
                .dict = dict,
            }) catch |err| {
                print("zstd-oracle: {s}\n", .{@errorName(err)});
                return 1;
            };
            try stdout_writer.interface.writeAll(target[0..frame_len]);
            return 0;
        }
        var in: Io.Reader = .fixed(source);
        _ = zstd.Writer.streamAllAlloc(arena, &in, &stdout_writer.interface, .{
            .level = level,
            .dict = dict,
        }) catch |err| {
            print("zstd-oracle: {s}\n", .{@errorName(err)});
            return 1;
        };
        return 0;
    }

    if (std.mem.eql(u8, args[1], "encode-oneshot")) {
        if (args.len != 3 and args.len != 4) {
            print("zstd-oracle: encode-oneshot needs <input-file> [level]\n", .{});
            return 1;
        }
        const level = if (args.len == 4) try parseLevel(args[3]) else .@"1";
        const source = try file_reader.interface.allocRemaining(arena, .limited(max_input_len));
        const target = try arena.alloc(u8, zstd.encode.maxCompressedLength(source.len));
        const frame_len = zstd.encode.compressAlloc(arena, source, target, .{
            .level = level,
        }) catch |err| {
            print("zstd-oracle: {s}\n", .{@errorName(err)});
            return 1;
        };
        try stdout_writer.interface.writeAll(target[0..frame_len]);
        return 0;
    }

    if (std.mem.eql(u8, args[1], "encode-stream")) {
        if (args.len != 3 and args.len != 4) {
            print("zstd-oracle: encode-stream needs <input-file> [level]\n", .{});
            return 1;
        }
        const level = if (args.len == 4) try parseLevel(args[3]) else .@"1";
        const source = try file_reader.interface.allocRemaining(arena, .limited(max_input_len));
        var in: Io.Reader = .fixed(source);
        _ = zstd.Writer.streamAllAlloc(arena, &in, &stdout_writer.interface, .{
            .level = level,
        }) catch |err| {
            print("zstd-oracle: {s}\n", .{@errorName(err)});
            return 1;
        };
        return 0;
    }

    if (std.mem.eql(u8, args[1], "decode-stream")) {
        if (args.len != 3) {
            print("zstd-oracle: decode-stream needs <frame-file>\n", .{});
            return 1;
        }
        _ = zstd.Reader.streamAllAlloc(
            arena,
            &file_reader.interface,
            &stdout_writer.interface,
            null,
        ) catch |err| {
            print("zstd-oracle: {s}\n", .{@errorName(err)});
            return 1;
        };
        return 0;
    }

    if (std.mem.eql(u8, args[1], "decode") or
        std.mem.eql(u8, args[1], "decode-dict") or
        std.mem.eql(u8, args[1], "decode-raw"))
    {
        const with_dict = !std.mem.eql(u8, args[1], "decode");
        const wanted: usize = if (with_dict) 5 else 4;
        if (args.len != wanted) {
            const suffix: []const u8 = if (with_dict) " <dict-file>" else "";
            print("zstd-oracle: {s} needs <frame-file> <cap-bytes>{s}\n", .{
                args[1],
                suffix,
            });
            return 1;
        }
        const cap = std.fmt.parseInt(usize, args[3], 10) catch {
            print("zstd-oracle: cap must be a byte count, got '{s}'\n", .{args[3]});
            return 1;
        };
        // The dictionary's bytes are read whole into the arena and parsed
        // once; the parse error vocabulary is the codec's own. `decode-raw`
        // takes format-free content instead (`initRaw`), which never fails.
        var dict: ?*const zstd.Dictionary = null;
        if (with_dict) {
            const dict_file = try Io.Dir.cwd().openFile(io, args[4], .{
                .allow_directory = false,
                .follow_symlinks = true,
            });
            var dict_buffer: [64 * 1024]u8 = undefined;
            var dict_reader: Io.File.Reader = .init(dict_file, io, &dict_buffer);
            const dict_source = try dict_reader.interface.allocRemaining(
                arena,
                .limited(max_input_len),
            );
            dict = loadDictionary(
                arena,
                dict_source,
                std.mem.eql(u8, args[1], "decode-raw"),
            ) catch return 1;
        }
        const source = try file_reader.interface.allocRemaining(arena, .limited(max_frame_len));
        const target = try arena.alloc(u8, cap);
        const decoded_len = zstd.decode.decompress(
            source,
            target,
            dict,
        ) catch |err| {
            print("zstd-oracle: {s}\n", .{@errorName(err)});
            return 1;
        };
        try stdout_writer.interface.writeAll(target[0..decoded_len]);
        return 0;
    }

    print("zstd-oracle: unknown mode '{s}'\n", .{args[1]});
    return 1;
}

/// `loadDictionary`: the dictionary lives in the arena and only its pointer
/// travels back; a `Dictionary` is over a megabyte, and keeping the value in
/// `main`'s frame alongside the parse's return slot would overflow an 8 MiB
/// thread stack in debug builds. `raw` takes `Dictionary.initRaw` instead of
/// the formatted parse.
fn loadDictionary(
    arena: Allocator,
    source: []const u8,
    raw: bool,
) !*const zstd.Dictionary {
    const storage = try arena.create(zstd.Dictionary);
    if (raw) {
        storage.* = zstd.Dictionary.initRaw(source);
    } else {
        storage.* = zstd.Dictionary.parse(source) catch |err| {
            print("zstd-oracle: dictionary parse: {s}\n", .{@errorName(err)});
            return error.DictionaryParse;
        };
    }
    return storage;
}

/// Parse a CLI-scale level argument (the implemented levels 1-15;
/// `Level.fromInt` refuses every other number).
fn parseLevel(text: []const u8) !zstd.encode.Level {
    const number = std.fmt.parseInt(u8, text, 10) catch {
        print("zstd-oracle: level must be 1 through 15, got '{s}'\n", .{text});
        return error.BadLevel;
    };
    return zstd.encode.Level.fromInt(number) orelse {
        print("zstd-oracle: level must be 1 through 15, got {d}\n", .{number});
        return error.BadLevel;
    };
}
