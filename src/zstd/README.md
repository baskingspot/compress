# zstd

Zstandard ([RFC 8878][rfc8878]) in pure Zig: an encoder with levels 1
through 19 (byte-identical to the pinned reference CLI's levels 1 through 19
on the file form) and a complete decoder — frames, blocks, the Huffman and
FSE entropy layers, the XXH64 content checksum, dictionaries (§5), and
streaming `std.Io` adapters. It is the `compress.zstd` namespace; it imports
only `std` and `fastmem`, and neither direction allocates on a codec path (the
`*Alloc` pumps allocate their buffer for the call).

The format is vendored at `docs/specs/rfc8878-zstd.txt`; `§` cites in
this directory are sections of that file.

## Usage

One call each way, over buffers you own:

```zig
const std = @import("std");
const zstd = @import("compress").zstd;

fn roundTrip(gpa: std.mem.Allocator, data: []const u8) !void {
    const frame = try gpa.alloc(u8, zstd.encode.maxCompressedLength(data.len));
    defer gpa.free(frame);
    const frame_len = try zstd.encode.compress(data, frame, .{});
    const plain = try gpa.alloc(u8, data.len); // the caller must know the size
    defer gpa.free(plain);
    const n = try zstd.decode.decompress(frame[0..frame_len], plain, null);
    std.debug.assert(std.mem.eql(u8, data, plain[0..n]));
}
```

A dictionary (§5) is parsed once and handed to either direction. The
`Dictionary` borrows the file bytes — keep them alive — and is about 1.3 MiB,
mostly the match tables the encoder looks up (level 1's fast table, level 2's
fast and dfast tables, and level 3's dfast pair). Encoder dictionary parity
is levels 1-3 only; levels 4-19 refuse a dictionary with
`error.DictionaryUnsupported` because their greedy/lazy/lazy2/btlazy2/btopt/
btultra/btultra2 paths need the CLI's dedicated dictionary search, which is
deferred:

```zig
// dict_file: the bytes of a `zstd --train` output, or any formatted
// dictionary (`Dictionary.initRaw` takes format-free content instead).
fn withDictionary(gpa: std.mem.Allocator, dict_file: []const u8, data: []const u8) !void {
    const dict = try zstd.Dictionary.parse(dict_file);
    const frame = try gpa.alloc(u8, zstd.encode.maxCompressedLength(data.len));
    defer gpa.free(frame);
    const frame_len = try zstd.encode.compress(data, frame, .{ .dict = &dict });
    const plain = try gpa.alloc(u8, data.len);
    defer gpa.free(plain);
    const n = try zstd.decode.decompress(frame[0..frame_len], plain, &dict);
    std.debug.assert(std.mem.eql(u8, data, plain[0..n]));
}
```

Streaming, through the `std.Io` interfaces. `Writer.Buffer(.@"1", 19)` is
about 1.5 MiB (`Buffer(.@"2", 20)` is 2.2 MiB for level 2, `Buffer(.@"3", 21)`
is 3.7 MiB for level 3, and the level 4-19 buffers range from about 5 MiB to
90 MiB at each level's default window) and `Reader.Buffer(1 MiB)` is 1.25 MiB:
keep them in static or heap storage.

```zig
fn compressTo(out: *std.Io.Writer, bytes: []const u8,
    buffer: *zstd.Writer.Buffer(.@"1", 19)) !void {
    var w: zstd.Writer = .init(.@"1", 19, out, buffer, .{});
    try w.writer.writeAll(bytes);
    try w.finish(); // required: it writes the last block and the checksum
}

fn decompressTo(out: *std.Io.Writer, in: *std.Io.Reader,
    buffer: *zstd.Reader.Buffer(1024 * 1024)) !void {
    var r: zstd.Reader = .init(1024 * 1024, in, buffer, null);
    _ = try r.reader.streamRemaining(out); // on ReadFailed, r.err says why
}
```

`zstd.Writer.streamAll(.@"1", 19, in, out, &buffer, .{})` and
`zstd.Reader.streamAll(1024 * 1024, in, out, &buffer, null)` pump a whole
stream in one call; `just example zstd encode FILE > FILE.zst` and
`just example zstd decode FILE.zst > FILE` run the example CLI. The example's
`encode` streams, so its frame carries the FCS-unknown header and the
streaming class — the bytes the CLI writes for `zstd -1 -c < FILE`. The
one-shot `encode.compress` is the form that declares the exact
Frame_Content_Size (single-segment when the input fits the window), which is
what `zstd -1 FILE -o OUT` writes.

## API

```text
const zstd = @import("compress").zstd;
// the surface: `encode`, `decode`, `Writer`, `Reader`, and the shared `Dictionary`

// A dictionary (§5): parse once and hand it to either direction. `parse`
// reads the formatted form (magic 0xEC30A437, the ID, the entropy tables,
// the 12 repcode bytes, then the content) and builds both directions'
// tables from that one parse, with `ZSTD_loadCEntropy`'s promotion rules
// deciding what a frame may reuse; `initRaw` takes format-free content. The
// value borrows `source` — no copy, no allocation — and is about 1.3 MiB:
// the parsed tree, the decode and encode tables (the four built tables
// twice over), the repcodes, the content slice, and the match tables the
// encoder looks up — level 1's fast table, level 2's fast (up to 1 << 16
// entries) and dfast (up to 1 << 14 each) tables, and level 3's long+small
// pair (the C keeps those in a `ZSTD_CDict` per level; here one dictionary
// value carries every implemented level's tables, so no frame pays to
// rebuild them).
zstd.Dictionary
zstd.Dictionary.parse(source: []const u8) ParseError!Dictionary
zstd.Dictionary.initRaw(content: []const u8) Dictionary
zstd.Dictionary.ParseError = error{
    Truncated,                // the source ends before the magic, the ID, or the 12 repcode bytes
    BadDictionaryMagic,       // no 0xEC30A437 magic: not the formatted form
    InvalidDictionaryId,      // Dictionary_ID is 0 (§5: "any value, except 0")
    InvalidDictionaryRepcode, // a repeat offset is 0 or above the content size
    MalformedHuffmanWeights,  // the literals tree (§4.2.1) — the block layer's name
    MalformedFseTable,        // one of the three FSE descriptions (§4.1.1)
};

// One-shot encode: one frame, header through checksum. With `options.dict`
// the frame names the dictionary's ID (levels 1-3), and the window and size
// class cover source + dictionary content, so the dictionary never expires
// mid-frame. Levels 4-19 refuse a dictionary with DictionaryUnsupported.
zstd.encode.Error = error{ BufferTooSmall, BufferRequired, DictionaryUnsupported }
zstd.encode.BufferedError = error{ BufferTooSmall, DictionaryUnsupported }
zstd.encode.AllocError = error{ BufferTooSmall, DictionaryUnsupported, OutOfMemory }
zstd.encode.compress(source: []const u8, target: []u8, options: Options)
    error{BufferTooSmall, BufferRequired, DictionaryUnsupported}!usize
    // The stack form keeps the level's workspace on the stack only while it
    // fits the documented ~2 MiB stack budget (levels 1-3). Levels 4-19's
    // workspace is larger (2.75 MiB to 81.3 MiB) and returns
    // `error.BufferRequired`: use `compressBuffered` or `compressAlloc`.
    // A dictionary at levels 4-19 returns `error.DictionaryUnsupported`
    // (levels 1-3 keep the dictionary byte class).
zstd.encode.compressBuffered(comptime max_level: Level, source: []const u8,
    target: []u8, buffer: *Buffer(max_level), options: Options)
    error{BufferTooSmall, DictionaryUnsupported}!usize
    // The same encoder over a caller-owned `Buffer(max_level)`, which serves
    // any runtime `options.level <= max_level` (documented precondition;
    // debug builds assert it). No allocation; about 64 KiB of thread stack.
    // Covers every implemented level, including levels 4-19.
zstd.encode.compressAlloc(allocator: Allocator, source: []const u8, target: []u8,
    options: Options) error{BufferTooSmall, DictionaryUnsupported, OutOfMemory}!usize
    // Allocates the `options.level`-sized `Buffer` from `allocator` for the
    // call, runs the encoder, and frees it before returning. Works for every
    // implemented level; `error.OutOfMemory` is the allocation failure.
zstd.encode.Buffer(comptime max_level: Level) type
    // literals 128 KiB + sequences 512 KiB + the finder tables every level
    // <= max_level can take (dictionary-attach widths included for 1-3;
    // dfast's H18/C18 pair, the lazy row matcher's hash+tag tables, the
    // hash-chain/btlazy2/btopt binary-tree table, and the optimal parser's
    // state + HC3 table for 11-19; from level 16 the tables share one pool,
    // whose size is the largest live long+small sum any served level uses):
    //   .@"1": long 1 << 15 entries (128 KiB), no small table (about 768 KiB)
    //   .@"2": long 1 << 16 (256 KiB) + small 1 << 14 (64 KiB) (about 960 KiB)
    //   .@"3": long 1 << 17 (512 KiB) + small 1 << 16 (256 KiB) (1.375 MiB)
    //   .@"4": long 1 << 18 + small 1 << 18 + tag 1 << 17 (about 2.75 MiB)
    //   .@"5", .@"6": long 1 << 19 + small 1 << 18 + tag 1 << 19 (about 4.13 MiB)
    //   .@"7", .@"8": long 1 << 20 + small 1 << 18 + tag 1 << 20 (about 6.63 MiB)
    //   .@"9": long 1 << 21 + small 1 << 18 + tag 1 << 21 (about 11.6 MiB)
    //   .@"10": long 1 << 22 + small 1 << 18 + tag 1 << 22 (about 21.6 MiB)
    //   .@"11": long 1 << 22 + small 1 << 18 + tag 1 << 22 + opt state
    //           (214,656 B, HC3 table included) (about 21.8 MiB)
    //   .@"12": long 1 << 23 + small 1 << 19 + tag 1 << 23 + opt state
    //           (about 42.8 MiB)
    //   .@"13": long 1 << 23 + small 1 << 22 (tag rows overlaid) + opt state
    //           + HC3 1 << 14 (51,201,668 B, about 48.8 MiB)
    //   .@"14": the same tables with HC3 1 << 17 (51,660,420 B, about 49.3 MiB)
    //   .@"15": long 1 << 23 + small 1 << 23 (tag rows overlaid) + opt state
    //           + HC3 1 << 17 (68,437,636 B, about 65.3 MiB)
    //   .@"16", .@"17", .@"18": the same level-15 capacity in one shared
    //           1 << 24-word table pool (68,437,636 B, about 65.3 MiB)
    //   .@"19": the level-15 pool plus level 19's 1 << 24-entry chain table:
    //           a 5 << 22-word pool + opt state + HC3 1 << 17 (85,214,852 B,
    //           about 81.3 MiB; the C's own level-19 estimate is about
    //           85.2 MB)
zstd.encode.DefaultBuffer // Buffer(.@"1"): about 768 KiB
zstd.encode.maxCompressedLength(input_len: usize) usize // 18-byte header cap + 3/block + input_len + 4
zstd.encode.Level = enum(u8) { @"1" = 1, @"2" = 2, @"3" = 3, @"4" = 4, @"5" = 5,
    @"6" = 6, @"7" = 7, @"8" = 8, @"9" = 9, @"10" = 10, @"11" = 11,
    @"12" = 12, @"13" = 13, @"14" = 14, @"15" = 15, @"16" = 16, @"17" = 17,
    @"18" = 18, @"19" = 19 }  // the CLI scale's numbers
zstd.encode.Options = struct { level: Level, dict: ?*const Dictionary } // .{}: level 1, no dictionary
    // level: the implemented classes, named by the CLI-scale number:
    //   @"1": the level-1 class — the `zstd -1` byte pin: the fast finder,
    //         minMatch 5/6/7 by size class, and the border pre-splitter.
    //   @"2": the level-2 class — the `zstd -2` byte pin: fast in the
    //         default, <= 128 KiB, and <= 16 KiB classes (hashLog 16 in the
    //         default class, minMatch 4 in the <= 16 KiB class), dfast in the
    //         <= 256 KiB class; the border pre-splitter on the fast classes
    //         and the chunk splitter on dfast. Byte-identical to the pinned
    //         CLI's `zstd -2` file form up to the level's 4-MiB job size.
    //   @"3": the double-fast (dfast) class — two hash tables (long + small),
    //         the two-candidate scan, the repcode pre-check reused —
    //         byte-identical to the pinned CLI's `zstd -3` up to the 8-MiB job
    //         size.
    //   @"4": dfast in the default and <= 128 KiB classes (widened to
    //         H18/C18), greedy in the <= 256 KiB (row matcher) and <= 16 KiB
    //         (hash chain) classes; byChunks1 pre-splitter on greedy.
    //   @"5": greedy in the default, <= 256 KiB, and <= 128 KiB classes (row
    //         matcher), lazy in the <= 16 KiB (hash chain) class; byChunks1.
    //   @"6": lazy in the default, <= 256 KiB, and <= 128 KiB classes (row
    //         matcher), lazy2 in the <= 16 KiB class; byChunks1.
    //   @"7": lazy in the default and <= 256 KiB classes, lazy2 in the
    //         <= 128 KiB and <= 16 KiB classes; byChunks1/2.
    //   @"8": lazy2 at every class; row matcher except the <= 16 KiB chain;
    //         byChunks2.
    //   @"9": lazy2 in the default (windowLog 22), <= 256 KiB, and <= 128 KiB
    //         classes, btlazy2 in the <= 16 KiB class; byChunks2.
    //   @"10": lazy2 in the default (H22), <= 256 KiB, and <= 128 KiB
    //         classes, btlazy2 in the <= 16 KiB class; byChunks2.
    //   @"11": lazy2 in the default (H22), btlazy2 in the <= 256 KiB
    //         (C18/H19) and <= 128 KiB (C17/H17) classes, btopt (the optimal
    //         parser) in the <= 16 KiB class; byChunks2.
    //   @"12": lazy2 in the default (H23), btlazy2 in the <= 256 KiB
    //         (C19/H19) and <= 128 KiB (C18/H17) classes, btopt with
    //         minMatch 3 (the HC3 table) in the <= 16 KiB class; byChunks2.
    //   @"13": btlazy2 in the default (C22/H22), btopt in the <= 256 KiB
    //         (C18/H19) and <= 128 KiB (C18/H17) classes with the
    //         post-sequence block splitter above 64 KiB, and btultra in the
    //         <= 16 KiB class.
    //   @"14": btlazy2 in the default (C22/H23), btopt with minMatch 3 in the
    //         <= 256 KiB and <= 128 KiB classes (post-split above 64 KiB),
    //         and btultra in the <= 16 KiB class.
    //   @"15": btlazy2 in the default (C23/H23), btopt with minMatch 3 in the
    //         <= 256 KiB and <= 128 KiB classes (post-split above 64 KiB),
    //         and btultra in the <= 16 KiB class.
    //   @"16": btopt in the default (W22 C22 H22), btultra in the <= 256 KiB
    //         (C19/H19) and <= 128 KiB (C18/H17) classes (post-split above
    //         64 KiB), and btultra2 (the two-pass first block) in the
    //         <= 16 KiB class.
    //   @"17": btopt in the default (W23 C23 H22, minMatch 4), btultra in the
    //         <= 256 KiB and <= 128 KiB classes, and btultra2 in the
    //         <= 16 KiB class.
    //   @"18": btultra in the default (W23 C23 H22, minMatch 3), btultra2 in
    //         the <= 256 KiB and <= 16 KiB classes, and btultra in the
    //         <= 128 KiB class.
    //   @"19": btultra2 in every size class — the default row is W23 C24 H22,
    //         minMatch 3, targetLength 256; its 1 << 24-entry chain table is
    //         the largest finder table.
    // Levels 4-19 are byte-identical to the pinned CLI's file form up to the
    // level's job size (8 MiB at levels 3-8, 16 MiB at levels 9-16, 32 MiB
    // at levels 17-19); above it the CLI's multithread form splits jobs, so
    // the pin there is round-trip-only. Another level is not representable; a
    // numeric level from a config maps with Level.fromInt and handles the null
    // at that boundary. Each level's `Writer` match-table region grows to the
    // tables that level needs and its default window is log 19 (level 1), 20
    // (level 2), 21 (levels 3-8), 22 (levels 9-16), or 23 (levels 17-19)
    // (`Writer.defaultWindowLog`), so
    // `Writer.Buffer(max_level, defaultWindowLog(level))` is its default.
    // dict: levels 1-3 keep the CLI's dictionary byte class; levels 4-19
    // return `error.DictionaryUnsupported` (their greedy/lazy/lazy2/btlazy2/
    // btopt/btultra/btultra2 dictionary paths need the CLI's dedicated
    // dictionary search, which is deferred).

// One-shot decode. `dict` seeds the frame's tables, repeat offsets, and
// history; `null` is the no-dictionary decode. The third parameter is
// required at every callsite (add `, null`): one form, no duplicate names,
// and the compiler marks every call that must decide.
zstd.decode.decompress(source: []const u8, target: []u8, dict: ?*const Dictionary)
    DecompressError!usize
zstd.decode.max_block_size: usize // 128 KiB, the largest block a frame can carry (§3.1.1.2.4)
zstd.decode.DecompressError = error{
    BufferTooSmall, // `target` cannot hold the decoded frame
    // frame layer (§3.1.1.1, §3.1.1.2, §5):
    BadMagic, ReservedBitSet, DictionaryRequired, DictionaryMismatch,
    BlockOversize, ReservedBlock,
    // literals and trees (§3.1.1.3.1, §4.2.1):
    MalformedLiteralsHeader, LiteralsTooLarge, TreelessLiteralsFirst, MalformedHuffmanWeights,
    // sequences and bitstreams (§3.1.1.3.2, §4.2.2):
    MalformedFseTable, MalformedSequencesHeader, RepeatModeFirst, ReservedModeBits,
    MissingStartBit, InvalidBitStream, BitstreamNotConsumed, ZeroOffset, OffsetTooFar,
    // frame end (§3.1.1):
    ContentSizeMismatch, WrongChecksum, Truncated,
};

// Streaming encode. One `Writer` writes one frame; `finish` is required.
// `streamAllAlloc` takes the level's default window: 19 for level 1 (about
// 1.5 MiB), 20 for level 2 (about 2.2 MiB), 21 for levels 3-8 (3.7 to 8.9 MiB
// depending on the capacity), 22 for levels 9-16 (about 15.9, 25.9, 26.1,
// 47.1, 53.1, 53.5, 69.5, and 69.5 MiB), and 23 for levels 17-19 (about 73.5,
// 73.5, and 89.5 MiB).
zstd.Writer.Buffer(comptime max_level: Level, comptime window_log: usize) type
    // history (1 << window_log) + block min(128 KiB, 1 << window_log)
    // + literals (the block) + the block's output (the block + 3)
    // + the finder's tables for every level <= max_level (dictionary-attach
    //   widths included at levels 1-3): long, small (dfast's small table or
    //   the lazy chain/btree table; from level 13 the row matcher's tag rows
    //   overlay it), the row matcher's tag table, and for levels 11-19 the
    //   optimal parser's state and HC3 table; from level 16 the tables share
    //   one pool, sized as in `encode.Buffer` above (the frame's own slices
    //   are narrower when no dictionary is in play)
    // + sequences 12 * (block / 3 + 1); window_log must be 10 to 31.
    // A buffer serves any runtime `options.level <= max_level` (documented
    // precondition; debug builds assert it).
zstd.Writer.default_window_log: usize // 19: a 512 KiB window, level 1's default row
zstd.Writer.level2_default_window_log: usize // 20: the level-2 class's window (1 MiB)
zstd.Writer.level3_default_window_log: usize // 21: the dfast class's window (2 MiB)
zstd.Writer.defaultWindowLog(level: Level) usize // 19, 20, 21 (levels 3-8), 22 (levels 9-16), or 23 (levels 17-19)
zstd.Writer.DefaultBuffer // Buffer(.@"1", default_window_log): about 1.5 MiB
zstd.Writer.init(comptime max_level: Level, comptime window_log: usize,
    output: *Io.Writer, buffer: *Buffer(max_level, window_log),
    options: encode.Options) Writer // write through `&w.writer`, then call `finish`
    // A dictionary is a levels 1-3 option: `init` asserts options.dict == null
    // above level 3; streamAll and streamAllAlloc return
    // error.DictionaryUnsupported instead (levels 4-19).
zstd.Writer.finish(w: *Writer) Io.Writer.Error!void // writes the last block and the checksum
zstd.Writer.streamAll(comptime max_level: Level, comptime window_log: usize,
    in: *Io.Reader, out: *Io.Writer, buffer: *Buffer(max_level, window_log),
    options: encode.Options) error{ReadFailed, WriteFailed, DictionaryUnsupported}!usize
zstd.Writer.streamAllAlloc(allocator: Allocator, in: *Io.Reader, out: *Io.Writer,
    options: encode.Options)
    error{ReadFailed, WriteFailed, OutOfMemory, DictionaryUnsupported}!usize
    // allocates Buffer(options.level, defaultWindowLog(options.level)) for the call;
    // a dictionary above level 3 fails with error.DictionaryUnsupported before
    // the allocation

// Streaming decode. One `Reader` decodes one frame.
zstd.Reader.Buffer(comptime window_len: usize) type
    // [window_len + 128 KiB + min(window_len, 128 KiB)]u8; `window_len` must be >= 1024
zstd.Reader.default_window_len: usize // 8 MiB
zstd.Reader.DefaultBuffer // Buffer(default_window_len): 8 MiB + 256 KiB
zstd.Reader.init(comptime window_len: usize, input: *Io.Reader, buffer: *Buffer(window_len),
    dict: ?*const Dictionary) Reader
    // consume through `&r.reader`; `r.err: ?Error` holds the cause after ReadFailed
zstd.Reader.Error = error{
    // every DecompressError name except BufferTooSmall, plus:
    WindowTooLarge, // the frame's Window_Size exceeds `window_len` (§3.1.1.1.2)
    StreamTooLong,  // a contiguous read larger than the window can hold
    ReadFailed,     // the Io.Reader error; the cause is in `r.err`
    EndOfStream,    // the Io.Reader end, reported after the checksum was verified
};

// One-call pumps: `streamFrame` decodes one frame, `streamAll` every frame in `in`.
// Both return the bytes written to `out` and report only the coarse ReadFailed;
// drive a `Reader` for the cause. The `*Alloc` pair allocates the default window.
zstd.Reader.streamFrame(comptime window_len: usize, in: *Io.Reader, out: *Io.Writer,
    buffer: *Buffer(window_len), dict: ?*const Dictionary) error{ReadFailed, WriteFailed}!usize
zstd.Reader.streamAll(comptime window_len: usize, in: *Io.Reader, out: *Io.Writer,
    buffer: *Buffer(window_len), dict: ?*const Dictionary) error{ReadFailed, WriteFailed}!usize
zstd.Reader.streamFrameAlloc(allocator: Allocator, in: *Io.Reader, out: *Io.Writer,
    dict: ?*const Dictionary) error{ReadFailed, WriteFailed, OutOfMemory}!usize
zstd.Reader.streamAllAlloc(allocator: Allocator, in: *Io.Reader, out: *Io.Writer,
    dict: ?*const Dictionary) error{ReadFailed, WriteFailed, OutOfMemory}!usize
```

The layers the decoder is built from are also public under `zstd.decode`:
`frame`, `block`, `literals`, `sequences`, `fse`, and `window` (the
Window_Size arithmetic of §3.1.1.1.2); most callers never need them. The
encoder's block layer stays internal — a zstd block depends on the frame's
state — so `encode` exposes only the names above.

## Behavior

- **Encode sizing.** `maxCompressedLength(n)` is `n + 3 * (n / 131072 + 1) +
  22` — an 18-byte header cap (the 4-byte Dictionary_ID included), 3 bytes per
  block, the 4-byte checksum — and stays inside the C's `ZSTD_COMPRESSBOUND`.
  A smaller `target` can still work when the data compresses; if it is too
  small, `compress` returns `error.BufferTooSmall` and `target`'s contents are
  unspecified.
- **Encode output.** Deterministic: the same input and options produce the same
  bytes. `compress` declares the exact Frame_Content_Size (§3.1.1.1.4) in the
  smallest form and always writes the XXH64 checksum. With `options.dict` the
  frame names the dictionary's Dictionary_ID (§3.1.1.1.1.6), in the smallest
  of the 1/2/4-byte forms — always written, never suppressed — and the level's
  window and size class cover the input plus the dictionary content, so the
  dictionary never expires mid-frame. Without a dictionary no ID is named.
  The window is the smallest power of two covering the input, floor 1 KiB,
  capped at the level's default-row window (512 KiB at level 1, 1 MiB at
  level 2, 2 MiB at levels 3-8, 4 MiB at levels 9-16, 8 MiB at levels 17-19);
  when the input fits it the frame is single-segment, and above the cap it
  declares the cap. A frame that attaches
  a dictionary at or below the source cutoff takes the dictionary's own hash
  width and match width (the C's `ZSTD_resetCCtx_byAttachingCDict`); a larger
  one copies the dictionary's match table into the frame's own. The cutoff is
  the CDict's strategy's — 8 KiB for fast, 16 KiB for dfast; the dictionary's
  file size decides its class and strategy, not the source's size class. A
  Writer, which cannot know its length, always attaches. A `Writer` cannot know the length
  when its header goes out, so its frames declare no Frame_Content_Size and
  always carry a `window_log`-sized Window_Descriptor.
- **Emission.** The ladder follows the CLI: a block that does not shrink by
  `(size >> 6) + 2` bytes (through btopt; the higher strategies tighten the
  shift) is stored raw; a block of one repeated byte becomes an RLE block,
  except the frame's first block, which is never RLE (a zstd ≤ 1.4.3 CLI
  convention); literals pick their Huffman modes from the C's ladder (floor
  64 literals through btlazy2, 32 at btopt, 16 at btultra, 8 at btultra2, a
  dictionary-valid tree at 6; `preferRepeat` below lazy only; the Huffman
  optimal-depth search from btultra on), and sequences use the C's fast
  heuristic
  (with
  `mult = 10 - strategy`: fast 9, dfast 8, greedy 7) through greedy and the
  integer bit-cost comparison (default vs previous vs compressed table) from
  lazy up. The finder above the ladder is the level and size class's:
  level 1 and level 2's fast classes run the fast scan (minMatch 4/5/6/7 by
  row); level 2's <= 256 KiB class, level 3, and level 4's default and
  <= 128 KiB classes run the dfast scan; levels 4-19 run the greedy, lazy,
  lazy2, btlazy2, or optimal parser by class (level 4 greedy in
  <= 256 KiB/<= 16 KiB; 5 greedy/lazy; 6 lazy/lazy2; 7 lazy/lazy2; 8 lazy2;
  9-10 lazy2/btlazy2; 11-12 lazy2 in the default class, btlazy2 in
  <= 256 KiB and <= 128 KiB, and the `btopt` optimal parser in <= 16 KiB,
  with the HC3 3-byte hash table at level 12's `minMatch` 3; 13-15 btlazy2 in
  the default class, `btopt` in <= 256 KiB and <= 128 KiB (13 without the HC3
  table, 14-15 with `minMatch` 3), and the `btultra` optimal parser in
  <= 16 KiB — fractional price weights, the extra literal lookahead, and the
  Huffman optimal-depth search; 16-19 run the optimal parser in every class:
  16-17 `btopt` in the default class and `btultra` in <= 256 KiB/<= 128 KiB,
  18 `btultra` in the default and <= 128 KiB classes and `btultra2` in
  <= 256 KiB, 19 `btultra2` everywhere; `btultra2` adds the two-pass first
  block, which seeds the price statistics with a throwaway `opt2` pass and
  parses the first block again), with the row
  match finder when the adjusted window log exceeds 14 and the hash chain
  below it (btlazy2 is the binary tree). The pre-block splitter is ported
  for every strategy the levels use: fast → `fromBorders`, dfast → `byChunks`
  level 0 (rate 43), greedy and lazy → level 1 (rate 11), lazy2 and btlazy2 →
  level 2 (rate 5), and btopt → level 3 (rate 1). From `btopt` on, when the
  adjusted window log is at least 17 (levels 13-15 above 64 KiB and the
  default class of levels 16-19), the post-sequence block splitter bisects
  one parser block's sequence list into multiple emitted blocks when the
  entropy-size estimate favors it, reconciling repeat offsets across
  partitions. Every frame is valid zstd that the CLI, libzstd, and this
  package's decoder accept, and the whole frame reproduces the pinned CLI
  v1.5.7's `zstd -1` through `zstd -19` bytes on the corpus shapes, on the
  tests' fixtures, and on the non-ASCII, RFC-text, mixed, random, rle, and
  over-512-KiB inputs of `just zstd-oracle`. Each level's pin is the CLI's
  file form with default threading, over inputs up to the level's job size
  (2 MiB at level 1, 4 MiB at level 2, 8 MiB at levels 3-8, 16 MiB at levels
  9-16, 32 MiB at levels 17-19): above it the CLI's multithreaded form splits
  the input into jobs whose boundary blocks no single-call encoder produces,
  so the pin there is round-trip-only. With a dictionary the target is the CLI's
  `zstd -D dict -1`, `-2`, and `-3`: the same form-matched parity, one-shot
  against the file form and `Writer` against the pipe form (level 1), over
  CLI-trained dictionaries — including the attach/copy switches at the 8-KiB
  (fast) and 16-KiB (dfast) source cutoffs and the frames for
  incomplete-statistics dictionaries, whose unpromoted tables degrade exactly
  as the C's do. Encoder dictionaries are refused at levels 4-19 with
  `error.DictionaryUnsupported` (the matching dictionary paths need the
  CLI's dedicated dictionary search, deferred). One deliberate difference can
  show up outside the pinned set: the C's old-decoder workaround (a 2-byte
  FSE description plus a 1-byte sequences bitstream emitted as a raw block)
  is not emitted here, so that rare frame is a few bytes shorter than the
  CLI's. The Huffman tree and weight-series tie order reproduces the C's
  exact bucket sort and quicksort (so tree descriptions match byte for byte,
  including equal-count symbols), and both of the C's literals heuristics are
  ported.
- **Encode streaming.** Nothing reaches `output` until the block region fills,
  you call `w.writer.flush()`, or `finish`; the frame header goes out with the
  first of those, and a `flush` with nothing buffered emits the header alone.
  A `flush` emits the buffered data as one complete block, so a decoder reading
  the output so far decodes every byte written; only `finish` writes the last
  block and the checksum trailer. `finish` is required and final: after it, or
  after a failed write, the writer returns `error.WriteFailed`. An empty
  writer's `finish` is still a frame: the header, one raw zero-size last block,
  and the checksum — 13 bytes. Blocks are `min(128 KiB, 1 << window_log)` bytes
  and the splits follow the block region, never the caller's write sizes; a
  `writableSliceGreedy` write onto a full region emits the block, never drops
  it. At level 1 the frames match the zstd CLI's own `zstd -1` output over a
  pipe byte for byte up to about 2 MiB, and the finder's parameters are that
  CLI class: windowLog 19, hashLog 14, and 7-byte hashing at the default
  `window_log`. Above 2 MiB the CLI's own pipe output splits its streaming
  jobs (its multi-threaded workers cut different blocks), so the pipe
  comparison stops there; the frames remain valid and every strict decoder
  accepts them. On inputs where the pre-block splitter cuts a block, the CLI's
  unknown-size pipe path runs its multithreaded compressor, which feeds the
  whole job to one frame chunk and cuts different boundaries from a chunked
  `Writer`; those frames stay round-trip-only. Levels 2-19's `Writer` frames
  run the streaming class (the `clevels.h` default row's widths and strategy
  with the caller's window log, e.g. level 2 windowLog 20, hashLog 16,
  minMatch 6; level 3 windowLog 21, hashLog 17, chainLog 16, 5-byte hashing;
  levels 4-12 the default row's dfast/greedy/lazy/lazy2 class and tables at
  `defaultWindowLog(level)`; level 12's lazy2 row is H23; levels 13-15's
  default row is btlazy2 with C22/H22, C22/H23, and C23/H23 at windowLog 22;
  and levels 16-19's default rows are the optimal parser: btopt at W22 C22
  H22 (level 16, `defaultWindowLog` 22), btopt at W23 C23 H22 minMatch 4
  (level 17), btultra at W23 C23 H22 minMatch 3 (level 18), and btultra2 at
  W23 C24 H22 minMatch 3 (level 19), each at windowLog 23; level 19's 8 MiB
  window is exactly the default `Reader`'s 8 MiB history). The CLI's pipe
  form at levels 2-19 chunks its
  input through the multithreaded path, so those frames are valid streams
  rather than a byte pin: every decoder accepts them and the oracle checks
  them.
- **Buffers.** You own every buffer, and neither direction keeps anything
  between calls. `decompress` writes only into `target`, leaves the bytes past
  the returned length untouched, and returns `error.BufferTooSmall` before any
  write that would pass the end; a declared Frame_Content_Size is checked
  against the output, never used to size anything. `encode.compressBuffered`
  and `Writer` put the encoder's heavy per-block arrays in the `Buffer` you
  provide (`encode.Buffer(max_level)`: about 768 KiB at .@"1", 960 KiB at
  .@"2", 1.375 MiB at .@"3", 48.8 MiB at .@"13", 49.3 MiB at .@"14",
  65.3 MiB at .@"15" through .@"18", and 81.3 MiB at .@"19";
  `Writer.Buffer(max_level, window_log)`: about 1.5 MiB at (.@"1", 19),
  2.2 MiB at (.@"2", 20), 3.6 MiB at (.@"3", 21), 53.1 MiB at (.@"13", 22),
  53.5 MiB at (.@"14", 22), 69.5 MiB at (.@"15", 22) and (.@"16", 22),
  73.5 MiB at (.@"17", 23) and (.@"18", 23), and 89.5 MiB at (.@"19", 23))
  instead of on the stack. A buffer is sized for the worst finder tables
  (dictionary-attach widths included) of every level <= `max_level` — from
  level 16 the tables share one pool sized to the largest live long+small sum
  any served level uses — and serves any runtime `options.level <= max_level`;
  a debug build asserts the precondition.
- **Windows.** The decoder's one-shot needs no window: a match can reach back
  into the output already in `target`, and — with a dictionary — into the
  dictionary content in front of it. §5's boundary is enforced: while the
  frame's decoded total is at most its Window_Size the whole dictionary is
  addressable (an offset may exceed Window_Size into it); once the total
  passes Window_Size the dictionary is out of reach, and a match that still
  references it is `OffsetTooFar`. The C's whole-buffer decoder is lenient
  here — it checks only the history it holds — so a frame hand-built to that
  leniency can decode there and fail here. A `Reader` keeps its history in
  the `Buffer` you give it: `window_len` bytes of history, one 128 KiB block
  of output, and room to stage one compressed block (a block is decoded from
  its end, so all of it is read first). A frame that declares a Window_Size
  above `window_len` fails with `WindowTooLarge` before any block is read;
  the default covers the 8 MiB window `zstd -19` writes on large input,
  exactly (8 MiB = `default_window_len`).
- **Dictionaries.** `zstd.Dictionary` is parsed once (§5) and seeds a frame's
  literals and FSE tables, its repeat offsets (the dictionary's 12 bytes in
  place of {1,4,8}), and its history (the content in front of the output).
  Both directions use the one value: the decoder takes the parsed decode
  tables, and the encoder takes the encode tables (with
  `ZSTD_loadCEntropy`'s promotion rules — a table is reused only when it
  covers what the frame needs, the literals tree only when it spans all 256
  symbols with no zero weight) and the content as matchable history. A
  frame that reuses a dictionary's tables carries Treeless literals and
  Repeat sequences from its first block, which is what a CLI-trained
  dictionary produces at level 1. A
  frame whose Dictionary_ID does not match the supplied dictionary fails
  `DictionaryMismatch`; a frame that names an ID with no dictionary supplied
  fails `DictionaryRequired` before any body byte; a frame with no ID decodes
  with or without a dictionary, and a supplied one still seeds it. The
  parse accepts the incomplete statistics some trainers emit (zero weights,
  tables short of the alphabet), which the C before v1.5.6 rejected. It is
  RFC-strict where the C is not: a literals tree deeper than §4.2.1's 11-bit
  limit is `MalformedHuffmanWeights`, so the C's own
  `http-dict-missing-symbols` fixture (a 12-bit tree) is rejected here.
  `initRaw` takes content-only dictionaries: no tables, the default repcodes,
  and no ID, so they never satisfy a frame that declares one. The value
  borrows its source bytes and must outlive every call that uses it.
- **Frames and trailing bytes.** `decompress` skips any skippable frames
  (§3.1.2), decodes the next frame, and ignores whatever follows; it never
  looks at a second frame. A `Reader` skips skippable frames, decodes one
  frame, and consumes `input` through that frame's last byte, so `input` is
  left at whatever follows. `Reader.streamAll` walks every frame until `input`
  ends: skippable frames produce no output, and trailing bytes that do not
  start a frame fail with `ReadFailed` (`BadMagic` is the cause).
- **Empty input.** Zero bytes is an error, because no frame began: `Truncated`
  from `decompress`, and `ReadFailed` (cause `Truncated`) from a `Reader` or
  `streamFrame`. `streamAll` treats it as a clean end with zero bytes. Encoding
  zero bytes is fine: a header, one raw 0-size last block, and the checksum.
- **Corrupt input.** Decoding stops at the first invalid byte with an error
  from the sets above. Sizes the input declares (blocks, windows,
  Frame_Content_Size, skippable frames) are checked against your buffers and
  never trusted; a 4 GiB skippable frame is skipped without buffering it.
- **Partial output.** The content checksum (§3.1.1) and Frame_Content_Size are
  checked at the end of the frame, so a corrupt frame can deliver output before
  the error. Trust the output only after the call returns without error or the
  `Reader` reports `EndOfStream`; after a failure a `Reader` stays failed.
- **Stack.** A compressed block decodes its literals into a 128 KiB buffer on
  the stack. Measured on aarch64 Linux, `decompress` and `Reader` need about
  160 KiB of thread stack in release builds and 210 KiB in debug, so give
  decoding threads 256 KiB or more. `encode.compress` needs about 1.5 MiB
  (debug and release alike, the level-3 buffer's worst case): the match
  finder's tables (512 KiB + 256 KiB at level 3), the literals buffer
  (128 KiB), and the sequence list (512 KiB) are stack scratch, the price of
  a one-shot with no allocator — give encoding threads 2 MiB or more.
  `encode.compressBuffered` and `Writer.streamAll` are the same encoders over a
  caller-owned `Buffer`, and need about 64 KiB of thread stack (measured by the
  same bisect: 37-48 KiB release, 41-57 KiB debug, flat from 600 KiB to 1.5 MiB
  of input; give them 64 KiB and keep the thread's own frames small).
  `encode.compress` only takes the stack form while the level's `Buffer` fits
  the ~2 MiB budget (levels 1-3); levels 4-19 return `error.BufferRequired`
  and must use `compressBuffered` or `compressAlloc`.
- **Allocation.** None on any codec path. `Reader.streamFrameAlloc` and
  `Reader.streamAllAlloc` allocate one `Reader.DefaultBuffer` (8 MiB + 256
  KiB); `Writer.streamAllAlloc` allocates
  `Writer.Buffer(options.level, Writer.defaultWindowLog(options.level))` — about
  1.5 MiB at level 1, 2.2 MiB at level 2, 3.7 MiB at level 3, 5.0 MiB at
  level 4, 6.4 MiB at levels 5-6, 8.9 MiB at levels 7-8, 15.9 MiB at level 9,
  25.9 MiB at level 10, 26.1 MiB at level 11, 47.1 MiB at level 12, 53.1 MiB
  at level 13, 53.5 MiB at level 14, 69.5 MiB at levels 15-16, 73.5 MiB at
  levels 17-18, and 89.5 MiB at level 19 — and
  `encode.compressAlloc` allocates the level's `encode.Buffer` (about 768 KiB
  for level 1 to about 81.3 MiB for level 19).
  Each is taken from your allocator for the call and freed before returning;
  a failed allocation is `error.OutOfMemory`.
- **Reader input.** `input` needs a buffer of at least 4 bytes; `Io.Reader.fixed`
  always qualifies. A contiguous `peek` or `take` of up to 128 KiB is served; a
  larger one fails with `StreamTooLong` when the window cannot hold it at the
  read position.

## Limitations

- Levels 1 through 19 only: levels 1-4 finish the fast/dfast band (level 2
  is fast except for the <= 256 KiB dfast class; level 4 is dfast in the
  default and <= 128 KiB classes and greedy in the <= 256 KiB and <= 16 KiB
  classes), levels 5-10 run greedy, lazy, lazy2, and btlazy2 by size class
  (level 9-10 default row windowLog 22, btlazy2 in the <= 16 KiB class),
  levels 11-12 add the `btopt` optimal parser in the <= 16 KiB class while
  their larger classes run lazy2 (default row) and btlazy2 (<= 256 KiB and
  <= 128 KiB), levels 13-15 run btlazy2 in the default class, `btopt` (with
  the post-sequence block splitter above 64 KiB) in the <= 256 KiB and
  <= 128 KiB classes, and `btultra` (fractional price weights, the extra
  literal lookahead, the HUF optimal-depth search, literals floor 16, and
  minGain shift 7) in the <= 16 KiB class, and levels 16-19 run the optimal
  parser in every class (btopt in levels 16-17's default class, btultra in
  level 18's default class and the <= 128 KiB / <= 256 KiB shoulders, and
  btultra2 — the two-pass first block — wherever the row selects it, which
  is every class at level 19; literals floor 8 and minGain shift 8). Levels
  20 and up are not representable (`--ultra`'s wider windows need LDM and
  exceed the default decoder's 8 MiB window). Levels 2-19 are byte-pinned on
  the CLI's file form only: their `Writer` frames run the same streaming
  classes (the default row's widths and strategy with the caller's window
  log) but are not byte-pinned against the CLI's pipe form, which chunks
  through the CLI's multithreaded path.
- Dictionaries are byte-pinned at levels 1, 2, and 3. A dictionary at levels
  4-19 returns `error.DictionaryUnsupported` rather than diverging from
  `zstd -D`: the greedy/lazy and optimal-parser dictionary output depends on
  the CLI's dedicated dictionary search (DDS), which is not ported yet.
- No trainer: a dictionary is an input. `zstd --train` (the CLI's fastCover)
  or any other tool produces the file, and `zstd.Dictionary` consumes it; an
  in-repo trainer is out of scope. Content-only dictionaries work through
  `initRaw`, but they name no Dictionary_ID, so they never satisfy a frame
  that declares one.
- On 32-bit targets, the one-call pumps count bytes in a `usize` (inside std's
  `streamRemaining`), so more than 4 GiB through one call overflows. Read or
  write through a `Reader`/`Writer` and count in a `u64` instead.

## Testing and benchmarks

`just test` runs the unit tests: frames built by hand or produced by `zstd`
1.5.7 and checked against it — including the encoder's own output, which
reproduces the CLI's `zstd -1` through `zstd -19` bytes on the recorded
fixtures and class boundaries — tables from the RFC, encode and decode round
trips at all nineteen levels (with a dictionary at levels 1-3), and a check
on every decode that no byte past the output was written.
`just zstd-oracle` cross-checks both directions against the reference CLI and
klauspost/compress at levels 1 through 19 on the corpus, non-ASCII, RFC-text,
mixed, random, rle, and over-512-KiB inputs — including the exact size-class
boundaries at every level, and one input above the low levels' job sizes,
where the pin is round-trip-only — including the strict Window_Size check the
C decoder does not make, plus the dictionary rows: a CLI-trained dictionary
over the corpus shapes, every `-D` frame decoded here and by klauspost's
`WithDecoderDicts` at levels 1-3, the mismatch matrix, the §5 boundary pair
with the CLI's own verdicts recorded, and the levels 4-19
`DictionaryUnsupported` refusals.
`just fuzz 1M` runs the fuzz targets (safe only), and `just check-32`
runs a large-frame probe on wasm32-wasi under wasmtime. `just corpus` generates
the hash-checked benchmark corpus, and `just bench` runs the local benchmarks;
local numbers are not performance claims.

## License

MIT, like the rest of the repository. Ports and vendored artifacts are
attributed in [`THIRD_PARTY.md`](../../THIRD_PARTY.md).

[rfc8878]: https://www.rfc-editor.org/rfc/rfc8878.txt
