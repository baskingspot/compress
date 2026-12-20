//! The command-line harness behind `just lz4-oracle`, which checks raw blocks
//! against github.com/pierrec/lz4/v4, liblz4, and lz4_flex in both directions.
//! The Python driver is `scripts/lz4_oracle.py`. A test tool, not part of the
//! codec: it allocates from the process arena.
//!
//! Usage:
//!   lz4-oracle encode <input-file> > block
//!   lz4-oracle encode-level <input-file> <level> > block
//!   lz4-oracle encode-frame <input-file> <level> <bsid> <linked> <block-crc>
//!                           <content-crc> <store-size> > frame
//!   lz4-oracle decode <block-file> <decoded-length> > out
//!   lz4-oracle decode-frame <frame-file> <decoded-capacity> > out
//!   lz4-oracle decode-frame-all <frames-file> <decoded-capacity> > out
//!   lz4-oracle verdicts <records-file> > one 1/0 line per record
//!
//! `verdicts` is the mutation sweep's batch entry. A records file is a
//! sequence of `u32-le decoded-length`, `u32-le block-length`, and the block,
//! to the end of the file; `1` means this decoder accepted the block at that
//! decoded length, `0` that it refused it. The driver compares the line up
//! against another decoder's.
//!
//! Exits 1 on a usage or codec error and prints the error name to stderr.

const std = @import("std");
const print = std.debug.print;
const parseInt = std.fmt.parseInt;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;

const lz4 = @import("compress").lz4;

const max_input_len = 1 << 30;

/// A record's `decoded-length` and `block-length` header, in bytes.
const record_header_len = 8;
/// The largest decoded length or block a record may declare, so a hostile
/// records file cannot ask for an unbounded allocation.
const record_max = 1 << 26;

/// One accept/refuse line per record. Success is this decoder's exact-length
/// contract: `decompressBlock` either writes `target.len` bytes or fails.
fn verdicts(arena: Allocator, records: []const u8, output: *Io.Writer) !void {
    var pos: usize = 0;
    while (pos < records.len) {
        if (records.len - pos < record_header_len) return error.MalformedRecords;
        const decoded_len = mem.readInt(u32, records[pos..][0..4], .little);
        const block_len = mem.readInt(u32, records[pos + 4 ..][0..4], .little);
        pos += record_header_len;
        if (decoded_len > record_max or block_len > record_max) return error.MalformedRecords;
        if (records.len - pos < block_len) return error.MalformedRecords;
        const block = records[pos..][0..block_len];
        pos += block_len;

        const target = try arena.alloc(u8, decoded_len);
        const accepted = if (lz4.decode.decompressBlock(block, target)) |_| true else |_| false;
        try output.writeAll(if (accepted) "1\n" else "0\n");
    }
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) {
        print("usage: lz4-oracle encode <input-file> > block\n", .{});
        print("       lz4-oracle encode-level <input-file> <level> > block\n", .{});
        print("       lz4-oracle encode-frame <input-file> <level> <bsid> <linked>\n", .{});
        print("         <block-crc> <content-crc> <store-size> > frame\n", .{});
        print("       lz4-oracle decode <block-file> <decoded-length> > out\n", .{});
        print("       lz4-oracle decode-frame <frame-file> <decoded-capacity> > out\n", .{});
        print("       lz4-oracle decode-frame-all <frames-file> <decoded-capacity>\n", .{});
        print("       lz4-oracle verdicts <records-file> > verdicts\n", .{});
        return 1;
    }

    const file = try Io.Dir.cwd().openFile(io, args[2], .{
        .allow_directory = false,
        .follow_symlinks = true,
    });
    var read_buffer: [64 * 1024]u8 = undefined;
    var file_reader: Io.File.Reader = .init(file, io, &read_buffer);
    const source = try file_reader.interface.allocRemaining(arena, .limited(max_input_len));

    var write_buffer: [64 * 1024]u8 = undefined;
    var stdout_writer: Io.File.Writer = .init(.stdout(), io, &write_buffer);
    defer stdout_writer.interface.flush() catch {};

    if (mem.eql(u8, args[1], "encode")) {
        if (args.len != 3) return 1;
        const target = try arena.alloc(u8, lz4.encode.maxCompressedBlockLength(source.len));
        const written = lz4.encode.compressBlock(source, target) catch |err| {
            print("lz4-oracle: {s}\n", .{@errorName(err)});
            return 1;
        };
        try stdout_writer.interface.writeAll(target[0..written]);
        return 0;
    }

    if (mem.eql(u8, args[1], "encode-level")) {
        if (args.len != 4) return 1;
        const level_number = parseInt(u8, args[3], 10) catch {
            print("lz4-oracle: level must be 1-12\n", .{});
            return 1;
        };
        const level = lz4.encode.Level.fromInt(level_number) orelse {
            print("lz4-oracle: unimplemented level\n", .{});
            return 1;
        };
        const target = try arena.alloc(u8, lz4.encode.maxCompressedBlockLength(source.len));
        const written = lz4.encode.compressBlockLevel(source, target, level) catch |err| {
            print("lz4-oracle: {s}\n", .{@errorName(err)});
            return 1;
        };
        try stdout_writer.interface.writeAll(target[0..written]);
        return 0;
    }

    if (mem.eql(u8, args[1], "encode-frame")) {
        if (args.len != 9) return 1;
        const level_number = parseInt(u8, args[3], 10) catch return 1;
        const level = lz4.encode.Level.fromInt(level_number) orelse return 1;
        const bsid = parseInt(u8, args[4], 10) catch return 1;
        const block_size: lz4.encode.BlockSize = switch (bsid) {
            4 => .@"64KB",
            5 => .@"256KB",
            6 => .@"1MB",
            7 => .@"4MB",
            else => return 1,
        };
        const linked = (parseInt(u8, args[5], 10) catch return 1) != 0;
        const block_crc = (parseInt(u8, args[6], 10) catch return 1) != 0;
        const content_crc = (parseInt(u8, args[7], 10) catch return 1) != 0;
        const store_size = (parseInt(u8, args[8], 10) catch return 1) != 0;
        const options: lz4.encode.Options = .{
            .level = level,
            .block_size = block_size,
            .linked_blocks = linked,
            .block_checksum = block_crc,
            .content_checksum = content_crc,
            .store_content_size = store_size,
        };
        const target = try arena.alloc(u8, lz4.encode.maxCompressedLength(source.len));
        const written = lz4.encode.compress(source, target, options) catch |err| {
            print("lz4-oracle: {s}\n", .{@errorName(err)});
            return 1;
        };
        try stdout_writer.interface.writeAll(target[0..written]);
        return 0;
    }

    if (mem.eql(u8, args[1], "decode")) {
        if (args.len != 4) return 1;
        const decoded_len = parseInt(usize, args[3], 10) catch {
            print("lz4-oracle: decoded length must be a byte count\n", .{});
            return 1;
        };
        const target = try arena.alloc(u8, decoded_len);
        const written = lz4.decode.decompressBlock(source, target) catch |err| {
            print("lz4-oracle: {s}\n", .{@errorName(err)});
            return 1;
        };
        try stdout_writer.interface.writeAll(target[0..written]);
        return 0;
    }

    if (mem.eql(u8, args[1], "decode-frame")) {
        if (args.len != 4) return 1;
        const capacity = parseInt(usize, args[3], 10) catch {
            print("lz4-oracle: capacity must be a byte count\n", .{});
            return 1;
        };
        const target = try arena.alloc(u8, capacity);
        const written = lz4.decode.decompress(source, target) catch |err| {
            print("lz4-oracle: {s}\n", .{@errorName(err)});
            return 1;
        };
        try stdout_writer.interface.writeAll(target[0..written]);
        return 0;
    }

    if (mem.eql(u8, args[1], "decode-frame-all")) {
        if (args.len != 4) return 1;
        const capacity = parseInt(usize, args[3], 10) catch {
            print("lz4-oracle: capacity must be a byte count\n", .{});
            return 1;
        };
        const target = try arena.alloc(u8, capacity);
        const buffer = try arena.create(lz4.Reader.Buffer);
        var input: Io.Reader = .fixed(source);
        var output: Io.Writer = .fixed(target);
        _ = lz4.Reader.streamAll(&input, &output, buffer) catch |err| {
            print("lz4-oracle: {s}\n", .{@errorName(err)});
            return 1;
        };
        try stdout_writer.interface.writeAll(target[0..output.end]);
        return 0;
    }

    if (mem.eql(u8, args[1], "verdicts")) {
        if (args.len != 3) return 1;
        verdicts(arena, source, &stdout_writer.interface) catch {
            print("lz4-oracle: malformed records file\n", .{});
            return 1;
        };
        return 0;
    }

    print("lz4-oracle: unknown command '{s}'\n", .{args[1]});
    return 1;
}
