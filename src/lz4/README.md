# lz4

LZ4 block and frame compression for Zig, available as `compress.lz4`: a raw
block encoder and decoder, the LZ4 frame format with XXH32 checksums, linked
blocks and skippable frames, high-compression levels, and streaming `std.Io`
adapters. It depends on `std`,
[fastmem](https://github.com/baskingspot/fastmem), and `src/internal/`, and
never allocates.

The frame format is vendored at `docs/specs/lz4-frame-format.md`; the block
format at `docs/specs/lz4-block-format.md`. Citations in this directory name a
heading of one of those files.

## Usage

Raw blocks, both directions over caller-owned buffers:

```zig
const std = @import("std");
const lz4 = @import("compress").lz4;

fn roundTripBlock(gpa: std.mem.Allocator, source: []const u8) !void {
    const block = try gpa.alloc(u8, lz4.encode.maxCompressedBlockLength(source.len));
    defer gpa.free(block);
    const n = try lz4.encode.compressBlock(source, block);

    const out = try gpa.alloc(u8, source.len);
    defer gpa.free(out);
    const written = try lz4.decode.decompressBlock(block[0..n], out);
    std.debug.assert(written == source.len);
    std.debug.assert(std.mem.eql(u8, source, out));
}
```

One-shot frames. `maxCompressedLength` bounds a whole frame; `decode.decompress`
takes the decoded capacity and returns the decoded length:

```zig
const std = @import("std");
const lz4 = @import("compress").lz4;

fn roundTripFrame(gpa: std.mem.Allocator, source: []const u8) !void {
    const options: lz4.encode.Options = .{ .level = .@"9", .block_size = .@"64KB" };
    const frame = try gpa.alloc(u8, lz4.encode.maxCompressedLength(source.len));
    defer gpa.free(frame);
    const written = try lz4.encode.compress(source, frame, options);

    const out = try gpa.alloc(u8, source.len);
    defer gpa.free(out);
    const decoded = try lz4.decode.decompress(frame[0..written], out);
    std.debug.assert(decoded == source.len);
    std.debug.assert(std.mem.eql(u8, source, out));
}
```

Streaming, through the `std.Io` interfaces. The named buffer types are large
(8,454,144 bytes for `Reader.Buffer` and 8,781,880 bytes for
`Writer.Buffer`): keep them in static or heap storage, not on the stack. The
one-call pumps take the buffer so they stack only the small writer or reader
state:

```zig
const std = @import("std");
const lz4 = @import("compress").lz4;

fn compressStream(
    gpa: std.mem.Allocator,
    in: *std.Io.Reader,
    out: *std.Io.Writer,
) !void {
    const buffer = try gpa.create(lz4.Writer.Buffer);
    defer gpa.destroy(buffer);
    _ = try lz4.Writer.streamAll(in, out, buffer, .{});
}

fn decompressStream(
    gpa: std.mem.Allocator,
    in: *std.Io.Reader,
    out: *std.Io.Writer,
) !void {
    const buffer = try gpa.create(lz4.Reader.Buffer);
    defer gpa.destroy(buffer);
    _ = try lz4.Reader.streamAll(in, out, buffer);
}
```

Direct `Writer` and `Reader` use follows the `std.Io` shape: write through
`&w.writer` and end the frame with `finish`; read through `&r.reader` and read
`r.err` after `error.ReadFailed`.

## API

```text
const lz4 = @import("compress").lz4;
// the surface: `encode`, `decode`, `Writer`, `Reader`

// Raw blocks. `compressBlock` is the level-1 fast encoder; `decompressBlock`
// takes `target.len` as the exact decoded length.
lz4.encode.maxCompressedBlockLength(input_len: usize) usize
    // LZ4's block bound: input_len + input_len / 255 + 16; input_len must be
    // at most lz4.encode.max_block_size (asserted). A `target` of this size
    // makes `compressBlock` infallible.
lz4.encode.max_block_size: usize // 0x7E00_0000, the reference block limit
lz4.encode.compressBlock(source: []const u8, target: []u8) error{BufferTooSmall}!usize
lz4.decode.decompressBlock(source: []const u8, target: []u8) DecompressError!usize
    // exact-length contract: returns target.len or DecompressionFailed
lz4.decode.decompressBlockBounded(source: []const u8, target: []u8) DecompressError!usize
    // target is capacity; returns decoded length, BufferTooSmall if it would exceed
lz4.decode.decompressBlockWithHistory(source: []const u8, target: []u8,
    history: []const u8) DecompressError!usize
    // bounded decode with linked history; only the last 64 KiB of `history` can be
    // referenced (offsets are at most 65,535)

// Compression levels: the frame/CLI scale. Level 1 is the fast block encoder
// (valid LZ4, not byte-pinned to liblz4). Levels 2-12 are byte-identical to
// liblz4 v1.10.0 `LZ4_compress_HC(level)` on independent blocks: 2 is lz4mid,
// 3-9 are hash chains with 4/8/16/32/64/128/256 searches (9 adds pattern
// analysis), and 10-12 are the optimal parser with 96/512/16384 searches
// (target lengths 64/128/4096; 12 is the ultra mode).
lz4.encode.Level = enum(u8) { @"1" = 1, @"2" = 2, @"3" = 3, @"4" = 4,
    @"5" = 5, @"6" = 6, @"7" = 7, @"8" = 8, @"9" = 9, @"10" = 10,
    @"11" = 11, @"12" = 12 }
lz4.encode.Level.fromInt(number: u8) ?Level // null above 12
lz4.encode.compressBlockLevel(source: []const u8, target: []u8, level: Level)
    error{BufferTooSmall}!usize
lz4.encode.compressBlockWithHistory(source: []const u8, target: []u8,
    history: []const u8, level: Level) error{BufferTooSmall}!usize
    // linked-block encode: matches may reach into the last 64 KiB of `history`

// Frame options. Defaults: independent 64 KB blocks, content checksum on, no
// block checksum, level 1. `store_content_size` applies to the one-shot
// encoder only; Writer always omits the content size (the length is unknown).
lz4.encode.BlockSize = enum(u3) { @"64KB" = 4, @"256KB" = 5, @"1MB" = 6, @"4MB" = 7 }
    // BlockSize.bytes() returns 65,536 / 262,144 / 1,048,576 / 4,194,304
lz4.encode.Options = struct {
    level: Level,             // default .@"1"
    block_size: BlockSize,    // default .@"64KB"
    linked_blocks: bool,      // default false (B.Indep set); true links blocks
    block_checksum: bool,     // default false (B.Checksum)
    content_checksum: bool,   // default true (C.Checksum)
    store_content_size: bool, // default true; one-shot omits the field when 0
}

// One-shot frame encode: one standard frame (header, blocks, EndMark, optional
// checksums). One-shot emulates liblz4's LZ4F_compressFrame: the block size ID
// is reduced to the smallest standard size fitting the source, a single-block
// frame forces independent blocks, and a zero-length source omits the content
// size field. The output matches liblz4 v1.10.0 LZ4F_compressFrame bytes for
// equal preferences at levels 2-12; level 1 is class parity only.
lz4.encode.maxCompressedLength(input_len: usize) usize
    // input_len + 8 * ceil(input_len / 65536) + 27 (saturating): the frame bound
    // with every block checksummed at the 64 KB declared size, a 19-byte header,
    // EndMark, and a content checksum
lz4.encode.compress(source: []const u8, target: []u8, options: Options)
    error{BufferTooSmall}!usize
    // stack form: 64 KB blocks about 384 KiB, 256 KB about 576 KiB, 1 MB about
    // 1.3 MiB, 4 MB about 4.3 MiB (the encoder state plus one block staging)
lz4.encode.Buffer // one-shot scratch: 4 MiB block staging + encoder state (4,522,040 bytes)
lz4.encode.compressBuffered(source: []const u8, target: []u8, buffer: *Buffer,
    options: Options) error{BufferTooSmall}!usize

// One-shot frame decode. `target` is capacity: returns the decoded length or
// BufferTooSmall. Decodes one standard frame, skipping leading skippable frames,
// and ignores trailing bytes. Empty input is Truncated; a skippable-only flow
// decodes zero bytes. Linked blocks reference the already-written target prefix.
lz4.decode.decompress(source: []const u8, target: []u8) DecompressError!usize
lz4.decode.DecompressError = error{
    BufferTooSmall,        // target cannot hold the decoded output (one-shot)
    Truncated,             // input ends inside a header, block, footer, or skippable
    BadMagic,              // not the standard or a skippable magic
    LegacyFrameUnsupported,// legacy magic 0x184C2102; legacy frames are not supported
    BadVersion,            // FLG version bits are not 01
    ReservedBitsSet,       // a reserved FLG or BD bit is set
    BadBlockSize,          // BD Block MaxSize ID is not 4..7
    BadHeaderChecksum,     // the descriptor checksum byte mismatches
    BlockTooLarge,         // block size over Block_Maximum_Size, declared or decoded
    DecompressionFailed,   // malformed LZ4 block payload
    WrongBlockChecksum,    // B.Checksum mismatch over the raw block bytes
    WrongChecksum,         // C.Checksum mismatch over the decoded content
    WrongContentSize,      // C.Size field differs from the decoded length
    DictionaryRequired,    // DictID flag set; no dictionary support
};

// Streaming encode: one Writer writes one frame. `init` writes nothing; the
// header is emitted lazily before the first output. `finish` writes EndMark and
// the optional content checksum; it is required and terminal (a finished or
// failed writer returns error.WriteFailed forever). Content size is always
// omitted (the streaming length is unknown).
lz4.Writer.Buffer // 4 MiB block assembly + 4 MiB compressed staging + 64 KiB linked
    // history + encoder state (8,781,880 bytes)
lz4.Writer.init(output: *Io.Writer, buffer: *Buffer, options: encode.Options) Writer
lz4.Writer.initInPlace(w: *Writer, output: *Io.Writer, buffer: *Buffer,
    options: encode.Options) void
lz4.Writer.finish(w: *Writer) Io.Writer.Error!void
lz4.Writer.streamAll(in: *Io.Reader, out: *Io.Writer, buffer: *Buffer,
    options: encode.Options) Io.Reader.StreamRemainingError!usize
    // returns the input bytes consumed; finish runs before returning

// Streaming decode: one Reader decodes one standard frame, skipping leading
// skippable frames, consuming exactly through the footer and leaving the next
// byte unread. `err` holds the cause after error.ReadFailed. An empty input is
// Truncated; a skippable-only flow ends cleanly with zero bytes. A peek or take
// larger than the 4 MiB serving region, or one that would need a fresh block
// beside unconsumed bytes, fails with StreamTooLong.
lz4.Reader.Buffer // 4 MiB compressed block staging + 4 MiB decoded serving region
    // + 64 KiB linked history (8,454,144 bytes)
lz4.Reader.init(input: *Io.Reader, buffer: *Buffer) Reader
lz4.Reader.reader: Io.Reader // read through `&r.reader`
lz4.Reader.err: ?Error // sticky detail after error.ReadFailed
lz4.Reader.Error = error{
    // every DecompressError name except BufferTooSmall, plus:
    StreamTooLong, // a contiguous request cannot fit in the serving region
    ReadFailed,    // the Io.Reader error; the cause is in `r.err`
    EndOfStream,   // the Io.Reader end, reported after the footer was verified
};
lz4.Reader.streamFrame(in: *Io.Reader, out: *Io.Writer, buffer: *Buffer)
    Io.Reader.StreamRemainingError!usize
    // decodes one standard frame, skipping leading skippable frames; returns
    // the decoded bytes and leaves the next byte unread
lz4.Reader.streamAll(in: *Io.Reader, out: *Io.Writer, buffer: *Buffer)
    Io.Reader.StreamRemainingError!usize
    // walks every frame and skippable frame to EOF; empty input and
    // skippable-only input return zero; trailing bytes that are not a frame fail
```

`Options` is an options bag: `{}` constructs the defaults, and a caller who
needs a constructor can write `lz4.encode.Options{ .level = .@"9", ... }`
naming every field.

## Behavior

- **Buffers and sizing.** The caller owns every buffer; `source` and `target`
  must not overlap. Nothing is allocated, retained, or freed, and no function
  takes an allocator. `encode.compress` puts the encoder state and one block
  staging region on the stack; `encode.compressBuffered` places both in the
  caller's `encode.Buffer`. `Writer.Buffer` and `Reader.Buffer` are fixed for
  the format's maximum 4 MiB block size and must outlive the writer or reader
  that references them.
- **Blocks.** `decompressBlock` keeps its exact-length contract: `target.len`
  is the decoded length and is returned on success. `decompressBlockBounded`
  treats `target` as a cap and returns the decoded length; it returns
  `BufferTooSmall` when the block would decode past the cap, and never writes
  past it. `decompressBlockWithHistory` adds linked history: matches may point
  into the last 64 KiB of `history` (offsets are at most 65,535), including
  matches that begin in the history and continue into the output. All block
  decoders are structurally permissive: they accept valid foreign blocks
  without the encoder-side five-literal and 12-byte tail margins.
- **Encoder output.** `compressBlock` follows the end-of-block restrictions
  (inputs shorter than 14 bytes are literals, the last match starts at least
  12 bytes before the end, and at least five trailing bytes are literals).
  Level 1 output is valid LZ4 with no promise of matching another encoder's
  bytes. Levels 2-12 are byte-identical to liblz4 v1.10.0 `LZ4_compress_HC` on
  independent blocks; linked-block HC frames are valid and decode everywhere,
  but do not promise byte parity with liblz4's streaming continue state.
- **Frame encode.** One frame: magic `0x184D2204`, descriptor, zero or more
  data blocks of at most `options.block_size`, EndMark, optional content
  checksum. A block that does not compress strictly smaller than its source is
  stored uncompressed (`0x80000000 | size`), matching liblz4. The header
  checksum is `(xxh32(descriptor, seed 0) >> 8) & 0xFF`. One-shot writes the
  content size field when `store_content_size` is true and the source is
  non-empty (a 0 value cannot be emitted with the flag, matching liblz4) and
  applies the optimal block-size-ID reduction and single-block
  forced-independent rule. `Writer` declares the requested block size ID
  verbatim, never writes a content size, and emits a partial block on
  `flush` or `finish`.
- **Frame decode.** Checksums and content size are always verified; there is
  no skip option. The frame header is validated for version, reserved bits,
  block size ID, and header checksum before any block is decoded. A DictID
  flag is refused with `DictionaryRequired` (no dictionary API). The legacy
  magic is refused with `LegacyFrameUnsupported`. Leading skippable frames
  (magic `0x184D2A50`..`0x184D2A5F`, masked `& 0xFFFFFFF0`) are skipped
  without buffering, using their declared 32-bit size; truncated skippable
  data fails `Truncated`. One-shot decode ignores trailing bytes; `Reader`
  leaves them unread; `Reader.streamAll` requires every byte after a frame to
  start another frame or skippable frame, failing `BadMagic` otherwise.
- **Error stickiness.** A `Reader` is `streaming` until its footer is verified
  (`error.EndOfStream`) or a failure sticks (`error.ReadFailed`, detail in
  `err`). Every later call reports the same error. A zero-length poll answers
  0 without filling. A contiguous request larger than the serving region, or
  one that would need a fresh block beside unconsumed bytes, records
  `StreamTooLong` and returns `error.ReadFailed`; it never asserts.
- **Limits.** Maximum frame header 19 bytes; block maximum size 4 MiB (IDs
  4-7); maximum match offset 65,535; linked history is exactly the last 64 KiB;
  skippable user data is up to 2^32-1 bytes and is discarded without
  allocation; content size is an informational u64, compared only at the
  footer and never used to size a buffer. `Reader.Buffer` is 8,454,144 bytes
  and `Writer.Buffer` is 8,781,880 bytes; `encode.Buffer` is 4,522,040 bytes.

## Limitations

No legacy frame format, no dictionary API, and no presets/acceleration knobs.
A `Reader` decodes one frame at a time and leaves the next frame unread; use
`streamAll` or a loop of readers for concatenated frames. `Writer` cannot
declare a content size because it does not know the length ahead of time.
Linked blocks are decoded fully; random access within a linked frame is not
available.

## Testing and benchmarks

`just test` runs the unit tests, including hand-composed block and frame
vectors, the CLI-generated frame fixtures, the corrupt-frame matrix, linked
and skippable flows, the streaming lifecycle regressions, and sentinel
overrun checks on every decode. `just lz4-oracle` cross-checks blocks, HC
levels 2-12, and frames against pierrec/lz4 v4.1.34, the pinned liblz4 v1.10.0
C seat and CLI, Python `lz4` 4.4.5, and lz4_flex 0.14.2 in both directions.
`just fuzz 10M` runs the fuzz targets and `just bench` the local benchmarks.
Local numbers are not claims; a claim names the run that produced it.

## License

MIT, like compress. The level-1 block encoder follows the match-finding
algorithm in pierrec/lz4 (BSD-3-Clause); the high-compression levels are a
port of lz4/lz4 v1.10.0's `lib/lz4hc.c` (BSD-2-Clause). See
[`THIRD_PARTY.md`](../../THIRD_PARTY.md).

[format]: ../../docs/specs/lz4-block-format.md
