# xz

xz (`.xz`) in pure Zig: a one-shot and streaming encoder and decoder for `.xz`
Streams whose Blocks use a single [LZMA2](#lzma2-chunks) filter. The container
— Stream Header, Block Header, Checks, Index, Stream Footer, concatenated
Streams and Stream Padding — is written and read to the vendored
specification; the LZMA2 chunk layer and the LZMA1 core are the private layers
beneath it. This is the `compress.xz` namespace; it imports only `std` and
`fastmem`, and it allocates nothing.

The container format is vendored at `docs/specs/xz-file-format.txt`; the LZMA
algorithm at `docs/specs/lzma-specification.txt`. `§` cites in this directory
are sections of the first file unless named otherwise.

## Usage

One-shot encode over buffers you own. The default level is `@"1"` (the `xz -1`
fast-mode class, a 1 MiB dictionary), so the caller-owned workspace is about
6.2 MiB and comes from the heap or static storage. `compress` itself keeps only
level `@"0"`'s smaller workspace (about 1.7 MiB) on the stack; the other levels
return `error.BufferRequired` and use `compressBuffered`:

```zig
const std = @import("std");
const xz = @import("compress").xz;

fn encode(gpa: std.mem.Allocator, plain: []const u8, out: *std.Io.Writer) !void {
    const cap = xz.encode.maxCompressedLength(plain.len);
    const compressed = try gpa.alloc(u8, cap);
    defer gpa.free(compressed);
    const buffer = try gpa.create(xz.Writer.Buffer(1024 * 1024)); // level 1's dictionary
    defer gpa.destroy(buffer);
    const n = try xz.encode.compressBuffered(1024 * 1024, plain, compressed, buffer, .{});
    try out.writeAll(compressed[0..n]);
}
```

Streaming encode, through the `std.Io` interfaces. The caller owns the encode
buffer (`Writer.Buffer(dict_len)`, the same type as `encode.Buffer(dict_len)`);
`dict_len` must be at least `options.level.dictionarySize()` (256 KiB, 1 MiB,
2 MiB, or 4 MiB for levels `@"0"`–`@"3"`), a documented precondition asserted
in debug builds. Write through `&w.writer`, then call `w.finish()`:

```zig
const std = @import("std");
const xz = @import("compress").xz;

fn encodeStreaming(gpa: std.mem.Allocator, in: *std.Io.Reader, out: *std.Io.Writer) !void {
    const buffer = try gpa.create(xz.Writer.Buffer(1024 * 1024));
    defer gpa.destroy(buffer);
    var w: xz.Writer = .init(1024 * 1024, out, buffer, .{});
    _ = try in.streamRemaining(&w.writer);
    try w.finish();
}
```

`xz.Writer.streamAll(dict_len, in, out, &buffer, options)` compresses a whole
input in one call; `just example xz encode FILE > FILE.xz`
runs the example CLI.

One-shot decode over buffers you own. `.xz` records no decoded length, so
`target` is a cap; `target` doubles as the LZMA sliding window, so a decoded
stream needs no separate dictionary buffer:

```zig
const std = @import("std");
const xz = @import("compress").xz;

fn decode(gpa: std.mem.Allocator, stream: []const u8, out: *std.Io.Writer) !void {
    const plain = try gpa.alloc(u8, 1024 * 1024); // a cap; .xz records no decoded length
    defer gpa.free(plain);
    const n = try xz.decode.decompress(stream, plain);
    try out.writeAll(plain[0..n]);
}
```

Streaming decode, through the `std.Io` interfaces. The caller owns the decode
buffer; `Reader.Buffer(dict_len)` holds the dictionary ring, the LZMA
probability tables, and the serving and chunk regions, and a Block whose LZMA2
dictionary exceeds `dict_len` fails `DictionaryTooLarge` before any payload
byte. The default buffer is about 8.2 MiB: place it in heap or static storage.

```zig
const std = @import("std");
const xz = @import("compress").xz;

fn decodeStreaming(gpa: std.mem.Allocator, in: *std.Io.Reader, out: *std.Io.Writer) !void {
    const buffer = try gpa.create(xz.Reader.DefaultBuffer);
    defer gpa.destroy(buffer);
    var r: xz.Reader = .init(xz.Reader.default_dict_len, in, buffer);
    _ = try r.reader.streamRemaining(out); // on ReadFailed, r.err says why
}
```

`xz.Reader.streamAll(xz.Reader.default_dict_len, in, out, &buffer)` decodes
every Stream and Stream Padding in `in`; `just example xz decode FILE.xz >
OUT` runs the example CLI.

## API

```text
const xz = @import("compress").xz; // four names: `encode`, `decode`, `Writer`, `Reader`

// ---- One-shot encode -----------------------------------------------------

// Compression levels, named by the xz CLI's fast-mode presets. The tag is the
// level number. Levels 4-9 are the BT/optimal-parser family and are not
// representable; `fromInt` returns null for them.
encode.Level = enum(u8) { @"0" = 0, @"1" = 1, @"2" = 2, @"3" = 3 }
encode.Level.fromInt(number: u8) ?Level
encode.Level.dictionarySize(level) usize // 256 KiB, 1 MiB, 2 MiB, 4 MiB

// The Block Check kinds the encoder can emit (and the decoder verifies),
// named by their xz Check IDs (§2.1.1.2).
encode.Check = enum(u4) { none = 0, crc32 = 1, crc64 = 4, sha256 = 0xa }

encode.Options = struct {
    level: Level = .@"1",  // the xz -1 fast-mode class, 1 MiB dictionary
    check: Check = .crc64, // xz CLI and Python lzma default
}

// The conservative output bound: 32 for empty input; otherwise
// input_len + 5 * ceil(input_len / 65536) + 128 (uncompressed-chunk fallback
// per 64 KiB chunk plus container overhead).
encode.maxCompressedLength(input_len: usize) usize

// The caller-owned encoder workspace, sized for a dictionary capacity of
// `dict_len` bytes (>= 4096): the sliding window plus 64 KiB staging, the
// hash-chain tables, a 64 KiB chunk-output region, and the LZMA probability
// tables. `Writer.Buffer(dict_len)` is the same type.
encode.Buffer(comptime dict_len: usize) type

// Compress `source` into target as one complete .xz Stream and return the
// Stream length. `target` should be at least
// maxCompressedLength(source.len). Level @"0" only: its workspace (about
// 1.7 MiB) rides the stack; levels @"1"..@"3" return error.BufferRequired.
encode.compress(source: []const u8, target: []u8, options: Options)
    error{ BufferTooSmall, BufferRequired }!usize

// The same over a caller-owned Buffer(dict_len), for every level whose
// dictionary is at most dict_len (a documented precondition, asserted in
// debug builds).
encode.compressBuffered(comptime dict_len: usize, source: []const u8,
    target: []u8, buffer: *Buffer(dict_len), options: Options)
    error{BufferTooSmall}!usize

// ---- Streaming encode ----------------------------------------------------

Writer.Buffer(comptime dict_len: usize) type // same as encode.Buffer(dict_len)

Writer.init(comptime dict_len: usize, output: *Io.Writer,
    buffer: *Buffer(dict_len), options: encode.Options) Writer
    // write input through `&w.writer`; options are fixed at init;
    // `dict_len >= options.level.dictionarySize()` (asserted in debug builds)
Writer.finish(w: *Writer) Io.Writer.Error!void
    // required: writes the Block ending (or the empty Stream) and flushes
    // `output`; the writer is poisoned afterwards, so later calls fail
Writer.writer // the Io.Writer interface; its block region is 64 KiB

// Compress everything `in` yields into one complete .xz Stream in `out` and
// return the number of input bytes consumed. `in` is consumed through its
// end; `out` is flushed. Does not allocate.
Writer.streamAll(comptime dict_len: usize, in: *Io.Reader, out: *Io.Writer,
    buffer: *Buffer(dict_len), options: encode.Options)
    Io.Reader.StreamRemainingError!usize

// ---- One-shot decode -----------------------------------------------------

// One-shot decode: the first Stream, Stream Header through Footer. `target` is
// a cap and the history window; the return value is the decoded length.
decode.decompress(source: []const u8, target: []u8) DecompressError!usize
decode.DecompressError = error{
    BufferTooSmall,             // `target` cannot hold the decoded Stream
    Truncated,                  // the input ended before the Stream did
    // container structure (§1.2, §2, §3, §4):
    BadVli,                     // non-minimal VLI, or longer than nine bytes
    BadMagic,                   // Stream Header Magic Bytes mismatch (§2.1.1.1)
    BadFooterMagic,             // Stream Footer Magic Bytes mismatch (§2.1.2.4)
    BadStreamFlags,             // Stream Flags byte 0 nonzero or reserved bits (§2.1.1.2)
    UnsupportedCheck,           // Check ID outside None, CRC32, CRC64, SHA-256
    WrongStreamHeaderChecksum,  // Stream Header CRC32 mismatch (§2.1.1.3)
    WrongStreamFooterChecksum,  // Stream Footer CRC32 mismatch (§2.1.2.1)
    BadBackwardSize,            // Footer Backward Size is not the Index size (§2.1.2.2)
    WrongStreamFlags,           // Footer Stream Flags differ from the Header's (§2.1.2.3)
    BadBlockHeader,             // reserved flags, truncated Filter Flags, or invalid Compressed Size
    BadPadding,                 // nonzero header, block, index, or Stream padding
    UnsupportedFilter,          // not exactly one LZMA2 filter (§5.3.1)
    BadFilterProperties,        // LZMA2 property byte invalid (§5.3.1)
    WrongBlockHeaderChecksum,   // Block Header CRC32 mismatch (§3.1.7)
    WrongBlockSize,             // LZMA2 stream and Block Compressed Size disagree (§3.1.3)
    WrongUncompressedSize,      // Block output and Block Uncompressed Size disagree (§3.1.4)
    WrongChecksum,              // the Block Check over the data does not match (§3.4)
    WrongIndexChecksum,         // Index CRC32 mismatch (§4.5)
    BadIndex,                   // invalid Unpadded Size or a size sum over 2^63 - 1
    IndexMismatch,              // record count or sizes differ from the Blocks (§4.2, §4.3)
    // the LZMA2 chunk layer and the LZMA core:
    BadLzma2Control,            // reserved control byte 0x03..0x7F
    BadLzma2Reset,              // chunk order breaks the dictionary/property reset rules
    BadLzmaProperties,          // LZMA properties byte out of range or over lc + lp <= 4
    InvalidRangeCode,           // range decoder's first byte is nonzero
    CorruptInput,               // range decoder finished with a nonzero code
    BadMatchDistance,           // match distance past the dictionary or decoded output
    UnexpectedEopm,             // LZMA end marker inside an LZMA2 chunk
    DecompressedSizeMismatch,   // an LZMA chunk symbol overruns its uncompressed size
    CompressedSizeMismatch,     // an LZMA chunk did not use its exact compressed size
};

// ---- Streaming decode ----------------------------------------------------

// Streaming decode: one `Reader` decodes one Stream through its Footer and
// leaves anything after it unread. You own the `Buffer`.
Reader.Buffer(comptime dict_len: usize) type
    // { ring: [dict_len]u8, probs: the LZMA probability tables (28,270
    //   bytes), chunk: [65536]u8, serve: [131072]u8 }; dict_len >= 4096
Reader.default_dict_len: usize // 8 * 1024 * 1024: xz -6 / liblzma's default
Reader.DefaultBuffer          // Buffer(default_dict_len): about 8.2 MiB
Reader.init(comptime dict_len: usize, input: *Io.Reader,
    buffer: *Buffer(dict_len)) Reader
    // read through `&r.reader`; `r.err: ?Error` holds the cause after ReadFailed
Reader.Error = error{
    // every DecompressError name except BufferTooSmall, plus:
    DictionaryTooLarge, // the Block's LZMA2 dictionary exceeds `dict_len`
    StreamTooLong,      // a contiguous read larger than the serving region
    ReadFailed,         // the Io.Reader error; the cause is in `r.err`
    EndOfStream,        // the clean end, reported after the Footer is verified
};

// One-call pumps over one Stream and over a whole file. They report only the
// coarse ReadFailed/WriteFailed; drive a `Reader` for the cause.
Reader.streamOne(comptime dict_len: usize, in: *Io.Reader, out: *Io.Writer,
    buffer: *Buffer(dict_len)) error{ ReadFailed, WriteFailed }!usize
Reader.streamAll(comptime dict_len: usize, in: *Io.Reader, out: *Io.Writer,
    buffer: *Buffer(dict_len)) error{ ReadFailed, WriteFailed }!usize
```

## Encoder levels and ratio

The encoder is the CLI's **fast-mode family** (`xz -0` through `-3` at
`-T1`): a 4-byte hash chain with a lazy match parser, all at `lc = 3, lp = 0,
pb = 2` (LZMA properties byte `0x5D`). The levels differ in dictionary size,
`nice_len`, and search depth:

| Level  | Dictionary | Property code | `nice_len` | Search depth | Buffer size |
| ------ | ---------- | ------------- | ---------- | ------------ | ----------- |
| `@"0"` | 256 KiB    | `0x0C`        | 128        | 4            | ~1.7 MiB    |
| `@"1"` | 1 MiB      | `0x10`        | 128        | 8            | ~6.2 MiB    |
| `@"2"` | 2 MiB      | `0x12`        | 273        | 24           | ~12.2 MiB   |
| `@"3"` | 4 MiB      | `0x14`        | 273        | 48           | ~24.2 MiB   |

The target is a **class pin, not byte parity**: every emitted Stream is valid
and decodes byte-exact through the xz CLI, Python's `lzma` module, and this
package's decoder, with a compression ratio in the same class as the matching
`xz -0`..`-3` preset. The output is deterministic: the same source and options
produce the same bytes, and the one-shot and an un-flushed `Writer` produce the
same bytes for the same input.

Measured sizes on the oracle shapes (CRC-64, `-T1`, xz 5.8.4, 2026-12-20;
bytes; reproduce with `just xz-oracle`, which prints the same table):

| shape | input | ours L0 / L1 / L2 / L3 | xz -0 / -1 / -2 / -3 | xz -6 |
| --- | ---: | --- | --- | ---: |
| text | 8,192 | 148 / 148 / 148 / 148 | 148 / 148 / 148 / 148 | 148 |
| random | 4,096 | 4,156 / 4,156 / 4,156 / 4,156 | 4,156 / 4,156 / 4,156 / 4,156 | 4,156 |
| rle | 133,005 | 180 / 180 / 180 / 180 | 160 / 160 / 160 / 160 | 160 |
| long text | 270,000 | 260 / 260 / 260 / 260 | 216 / 216 / 216 / 216 | 216 |
| word text | 1,275,345 | 383,832 / 386,940 / 397,748 / 402,056 | 390,772 / 386,532 / 397,760 / 401,700 | 355,740 |

The small fixed overhead differences on the tiny rle/long-text outputs are the
chunk-header/backlog shape of this encoder's 64 KiB chunking; on the 1.28 MB
word-text shape each level lands within 0.2% of its `xz` fast counterpart, and
`xz -6` (the BT4/optimal-parser class) stays out of reach as expected.

## Behavior

- **Buffers and stack (encoder).** The encoder allocates nothing. Every
  `Buffer(dict_len)` holds the sliding window plus 64 KiB staging, one 32-bit
  chain link per dictionary byte, a power-of-two 32-bit hash head table (one
  bucket per ~4 bytes of `dict_len`, clamped to 2^10..2^21 buckets), a 64 KiB
  chunk-output region, and the 28,270-byte LZMA probability tables. At the four
  level dictionaries that is about 1.7, 6.2, 12.2, and 24.2 MiB; place it on
  the heap or in static storage. `encode.compress` puts only level `@"0"`'s
  `Buffer(256 KiB)` on the stack (about 1.7 MiB, inside the package's ~2 MiB
  stack budget) and returns `error.BufferRequired` for levels `@"1"`–`@"3"`;
  `encode.compressBuffered` takes a caller-owned buffer for every level.
  `Writer.init` asserts `dict_len >= options.level.dictionarySize()` in debug
  builds (a documented precondition); the larger buffer only provides room,
  and the level still sets the match distance and the emitted dictionary
  property byte. The `Writer`'s own frame is KiB-scale.
- **Options.** `encode.Options.level` defaults to `@"1"` (the `xz -1` class,
  1 MiB dictionary); `encode.Options.check` defaults to `.crc64`, matching the
  xz CLI and Python. `Level.fromInt` returns `null` for levels 4–9: the BT4 /
  optimal-parser family is a different encoder and is not representable.
- **Container emission.** One `compress` call or one `Writer` emits one
  Stream with at most one Block. A non-empty input gets the minimal 12-byte
  Block Header: flags `0x00` (one filter, no optional Compressed/Uncompressed
  Size fields), Filter ID `0x21` (LZMA2), one property byte (the level's
  dictionary code), three zero padding bytes, and the CRC32 (§3.1). Empty input
  emits the 32-byte zero-Block Stream — Header, empty Index, Footer — byte for
  byte what the xz CLI and Python write for the selected Check, and it never
  allocates a Block. Block Padding, the Check (§3.4), a single-record Index
  (§4), and the Stream Footer (§2.1.2) follow the specification; no BCJ, ARM64,
  or Delta filter is emitted.
- **LZMA2 chunks.** Each input chunk is at most 64 KiB uncompressed
  (uncompressed size field ≤ 65536), so the compressed-size field can never
  overflow and a chunk's LZMA payload is emitted only when it is smaller than
  the uncompressed chunk; otherwise the chunk falls back to an uncompressed
  chunk (control `0x01` with dictionary reset for the first chunk, `0x02`
  after it). The first LZMA chunk is mode 3 (`0xE0`: dictionary reset, state
  reset, properties); after an uncompressed chunk the next LZMA chunk resets
  state and carries properties (`0xC0`) if no LZMA chunk has yet done so or
  resets state alone (`0xA0`); consecutive LZMA chunks continue (`0x80`). The
  chunk stream ends with the `0x00` end marker; no LZMA end-of-payload marker
  is emitted.
- **Checks (encoder).** `Options.check` selects None (`0x00`), CRC32 (`0x01`),
  CRC-64 (`0x04`), or SHA-256 (`0x0A`, §2.1.1.2). The Check is computed over
  the original uncompressed data and stored little-endian (raw 32-byte digest
  for SHA-256, §3.4). A reserved ID cannot be requested.
- **Output bound.** `maxCompressedLength(input_len)` is 32 for empty input and
  `input_len + 5 * ceil(input_len / 65536) + 128` otherwise, covering the
  uncompressed fallback (3 bytes of chunk header per 64 KiB), the worst LZMA
  chunk header, Block padding, the largest Check, the Index record, and the
  Stream Header/Footer. `compress` writes only inside `target` and returns
  `error.BufferTooSmall` before writing past it; `target` contents are
  unspecified after an error. `Writer` has no output bound: it writes what it
  encodes and reports `error.WriteFailed` from the output.
- **Streaming writer lifecycle.** Input accumulates in `Writer.Buffer`'s 64 KiB
  block region and is encoded as chunks when the region fills, on
  `&w.writer.flush()`, and on `finish`. A `flush` emits any buffered input as a
  chunk (usually shorter than 64 KiB) and flushes `output`; it does not end the Stream, so more input
  may follow. `finish` is required: it writes the end marker, Block Padding,
  Check, Index, and Footer (or the empty Stream if no input was written),
  flushes `output`, and poisons the writer; a failed or finished writer reports
  `error.WriteFailed` on every later call. The source is the match history
  within the Buffer's window, so no separate history is needed.
- **Buffers (decoder).** You own every buffer; nothing is allocated, freed, or
  retained, and no function takes an allocator. `decompress` writes only into
  `target`, leaves the bytes past the returned length untouched, and returns
  `error.BufferTooSmall` before any write past the cap. `target` is also the
  history window: a match reads its bytes from `target`, so no ring is needed.
  A `Reader` decodes into its `Buffer`'s serving region and keeps history in
  the same buffer's ring; every decoded byte is hashed once for the Block Check
  and stored once into the ring.
- **The dictionary.** The LZMA2 filter property byte names a dictionary from
  4 KiB to 4 GiB - 1 (§5.3.1). A `Reader` whose `Buffer(dict_len)` is smaller
  than the declared dictionary fails `DictionaryTooLarge` at the Block Header,
  before any LZMA2 byte; this bounds the caller's memory regardless of what the
  stream declares. The one-shot decoder has no separate cap: distances are
  checked against the dictionary size and against the bytes decoded since the
  last dictionary reset. `Buffer(dict_len)` accepts any `dict_len` at least
  4096, including the format's 6 KiB, 12 KiB, and 24 KiB sizes; matches wrap
  the ring by position, not by a power-of-two mask.
- **Checks (decoder).** All four defined Check types are verified per Block
  against the uncompressed data: None (`0x00`), CRC32 (`0x01`), CRC64 (`0x04`),
  and SHA-256 (`0x0A`, §2.1.1.2, §3.4). A reserved Check ID is refused with
  `UnsupportedCheck` at the Stream Header, before any Block; a wrong Check is
  `WrongChecksum`, distinct from the metadata CRC32 errors
  (`WrongStreamHeaderChecksum`, `WrongStreamFooterChecksum`,
  `WrongBlockHeaderChecksum`, `WrongIndexChecksum`).
- **Filters.** Only one filter is supported: LZMA2, last in the chain, ID
  `0x21`, one property byte (§5.3.1). Any other filter ID, any multi-filter
  chain (BCJ, ARM64, Delta), and a reserved filter count fail
  `UnsupportedFilter` at the Block Header, before any payload; a malformed
  LZMA2 property byte fails `BadFilterProperties`. The LZMA properties byte
  inside an LZMA2 chunk must decode to `lc <= 4`, `lp <= 4`, `lc + lp <= 4`,
  and `pb <= 4` (liblzma's LZMA2 range); anything else is
  `BadLzmaProperties`.
- **Corrupt input.** Decoding stops at the first invalid field or byte with an
  error from the sets above. The optional Compressed Size and Uncompressed Size
  fields in a Block Header are checked against the real Block values; padding
  bytes in Block Headers, Block Padding, Index Padding, and Stream Padding must
  be zero (`BadPadding`); every Block Header, Index, Stream Header, and Stream
  Footer CRC-32 is verified; and the Index is verified in constant memory: the
  real Blocks' `(unpadded_size, uncompressed_size)` pairs are hashed with
  SHA-256 as they are decoded, the Index records are hashed the same way, and
  the count and totals are compared (`IndexMismatch`, `BadIndex`). The
  compressed size declared in a Block Header bounds the LZMA2 stream's input
  as well as being checked (`WrongBlockSize`), so a tiny Block cannot be
  expanded past it. One-shot `target` contents are unspecified after an error,
  and a `Reader`'s output is unverified until its Block Checks and Index
  verify.
- **After the Stream.** `decompress` decodes the first Stream and ignores
  whatever follows it (the format allows more Streams and Stream Padding there,
  §2). `Reader` consumes `input` exactly through the Stream Footer's last byte
  and leaves the rest unread; a fresh `Reader` there reads the next Stream.
  `Reader.streamAll` walks the whole file: it decodes every Stream, consumes
  Stream Padding in four-byte null groups (§2.2), allows trailing padding and
  no padding, and fails on garbage where a Stream should start or on padding
  that is not a multiple of four bytes. `streamAll` reports only
  `error.ReadFailed`; a `Reader` driven at a bad Stream start records the
  specific error (`BadMagic`, `BadStreamFlags`, and so on) in `err`.
- **Empty input (decoder).** Zero bytes is `Truncated` from `decompress` and
  from a `Reader`: no Stream began. `streamAll` treats a zero-byte input as the
  walk's clean end (zero Streams). An empty _Stream_ is the 32-byte Header +
  empty Index + Footer and decodes to zero bytes; a Block with the empty LZMA2
  stream (the single byte `0x00`) is also legal.
- **LZMA2 chunks (decoder).** The chunk wire format is not in the vendored xz
  specification (§3.2 leaves filter-specific data out of scope); the decoder
  follows liblzma 5.8.4's `lzma2_decoder.c` and `lzma_decoder.c` for the chunk
  control bytes, sizes, reset modes, exact size accounting, and end marker
  rules. The reset state machine rejects a first chunk that does not reset the
  dictionary (`BadLzma2Reset`), an LZMA chunk that needs properties without
  providing them (`BadLzma2Reset`), a reserved control byte
  (`BadLzma2Control`), an LZMA-level end marker inside a chunk
  (`UnexpectedEopm`), and chunk sizes that do not match the range-coded data
  (`CompressedSizeMismatch`, `DecompressedSizeMismatch`).
- **Reader input.** `input` needs a buffer of at least one byte;
  `Io.Reader.fixed` always qualifies. A contiguous `peek` or `take` of up to
  64 KiB is always served; a larger request can fail with `error.ReadFailed`
  and `err == .StreamTooLong`, and a request larger than the 128 KiB serving
  region always does. Once used, a `Reader` addresses itself through
  `&r.reader`; do not move it after the first read.
- **Stack (decoder).** `decompress` keeps about 29 KiB on the stack (the LZMA
  probability tables) plus a 1 KiB Block Header buffer. A `Reader` keeps its
  28,270-byte probability state and its 64 KiB chunk and 128 KiB serving
  regions in the caller's `Buffer`, and its own stack use is KiB-scale. The
  default buffer is about 8.2 MiB: allocate it on the heap or in static
  storage, never as a stack local.

## Limitations

- **Encoder levels `@"0"`–`@"3"` only.** The fast-mode hash-chain family is
  implemented; levels 4–9 (BT4, optimal parser) are not representable and
  `Level.fromInt` returns `null`. The ratio is a class pin against `xz -0`..`-3`
  (and recorded against `-6` for context), not byte parity with the CLI.
- **Single Stream, single Block, no multi-threading.** One call emits one
  Stream with zero (empty input) or one Block; the decoder accepts any number
  of Blocks and Streams.
- **LZMA2 only, alone in the chain.** The encoder emits a single LZMA2 filter
  and no BCJ, ARM64, or Delta filter; the decoder refuses Blocks whose filter
  list is not exactly one LZMA2 filter (`UnsupportedFilter`).
- **No `.lzma` format.** Only `.xz` Streams are encoded and decoded; the
  legacy 13-byte `.lzma` header and its size/EOPM modes are out of scope.
- **Four Checks.** The encoder emits None, CRC32, CRC-64, or SHA-256; reserved
  Check IDs cannot be requested, and the decoder rejects them
  (`UnsupportedCheck`) rather than decoding with a warning.
- **LZMA2 property range.** `lc + lp <= 4` with `lc, lp, pb <= 4`; the encoder
  always writes `lc = 3, lp = 0, pb = 2`, and the wider `.lzma` property range
  is not accepted inside LZMA2 (the format forbids it).
- **Dictionary cap.** A `Reader` refuses a Block whose declared dictionary
  exceeds its `Buffer(dict_len)`; `xz -9` (64 MiB) needs
  `Buffer(64 * 1024 * 1024)` or the one-shot `decompress`, whose history is
  the caller's target. An encoder `Buffer(dict_len)` must cover the level's
  dictionary; a level whose dictionary exceeds `dict_len` is a caller
  precondition violation.

## Testing and benchmarks

`just test` runs the unit tests: the hand-composed minimal streams (the
32-byte empty Stream for each Check, the `"Hello\nWorld!\n"` Stream for each
Check, multi-Stream and padding cases), the curated XZ Utils 5.8.4
`tests/files` good, bad, and unsupported `.xz` vectors committed as base64
under `src/xz/testdata/`, the LZMA2 raw chunk probes, the reset state
machine, the encoder's own output pins, level/check/size round-trips, the
`maxCompressedLength` bound, and the streaming reader and writer lifecycle
contracts. Every decode test pre-fills its target with the sentinel cycle and
checks that the bytes past the decoded length are untouched.
`just fuzz 1M` runs the fuzz targets (safe only): the golden corpus, strict
prefixes, mutations, the one-shot/Reader differential, random reader
operations, the range decoder and LZMA2 chunks, the container parser, and an
encode round-trip target.
`just xz-oracle` cross-checks both directions against the pinned `xz` CLI and
Python's `lzma` module: decode presets, Check matrix, dictionary and property
corners, multi-block and multi-Stream files, the committed fixtures, and a
corruption and truncation battery; encode levels `0`–`3` over the corpus
shapes and boundary sizes, the Check matrix, xz CLI/Python/our-decoder
verification, and the measured size report against `xz -0`..`-3` and `-6`.
`just bench` does not cover xz yet.

## License

MIT, like the rest of the repository. The vendored fixtures and the
reference behaviour are attributed in [`THIRD_PARTY.md`](../../THIRD_PARTY.md).
