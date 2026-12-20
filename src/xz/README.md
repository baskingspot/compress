# xz

xz (`.xz`) in pure Zig: a streaming and one-shot decoder for `.xz` Streams
whose Blocks use a single [LZMA2](#filters) filter. The container — Stream
Header, Block Header, Checks, Index, Stream Footer, concatenated Streams and
Stream Padding — is decoded to the vendored specification; the LZMA2 chunk
layer and the LZMA1 core are the private layers beneath it. This is the
`compress.xz` namespace; it imports only `std` and `fastmem`, and it allocates
nothing.

The container format is vendored at `docs/specs/xz-file-format.txt`; the LZMA
algorithm at `docs/specs/lzma-specification.txt`. `§` cites in this directory
are sections of the first file unless named otherwise.

This slice is the **decoder**: `xz.decode` and `xz.Reader`. There is no
encoder yet; the public surface grows `xz.encode` and `xz.Writer` when it
lands.

## Usage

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

Streaming, through the `std.Io` interfaces. The caller owns the decode buffer;
`Reader.Buffer(dict_len)` holds the dictionary ring, the LZMA probability
tables, and the serving and chunk regions, and a Block whose LZMA2 dictionary
exceeds `dict_len` fails `DictionaryTooLarge` before any payload byte. The
default buffer is about 8.2 MiB: place it in heap or static storage.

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
FILE` runs the example CLI.

## API

```text
const xz = @import("compress").xz; // two names: `decode`, `Reader`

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

## Behavior

- **Buffers.** You own every buffer; nothing is allocated, freed, or retained,
  and no function takes an allocator. `decompress` writes only into `target`,
  leaves the bytes past the returned length untouched, and returns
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
- **Checks.** All four defined Check types are verified per Block against the
  uncompressed data: None (`0x00`), CRC32 (`0x01`), CRC64 (`0x04`), and
  SHA-256 (`0x0A`, §2.1.1.2, §3.4). A reserved Check ID is refused with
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
- **Empty input.** Zero bytes is `Truncated` from `decompress` and from a
  `Reader`: no Stream began. `streamAll` treats a zero-byte input as the walk's
  clean end (zero Streams). An empty *Stream* is the 32-byte Header + empty
  Index + Footer and decodes to zero bytes; a Block with the empty LZMA2
  stream (the single byte `0x00`) is also legal.
- **LZMA2 chunk layer.** The chunk wire format is not in the vendored xz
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
- **Stack.** `decompress` keeps about 29 KiB on the stack (the LZMA
  probability tables) plus a 1 KiB Block Header buffer. A `Reader` keeps its
  28,270-byte probability state and its 64 KiB chunk and 128 KiB serving
  regions in the caller's `Buffer`, and its own stack use is KiB-scale. The
  default buffer is about 8.2 MiB: allocate it on the heap or in static
  storage, never as a stack local.

## Limitations

- **Decoder only.** There is no `xz.encode` and no `xz.Writer` yet; the
  encoder is a later change.
- **LZMA2 only, alone in the chain.** Blocks whose filter list is not exactly
  one LZMA2 filter (BCJ, ARM64, Delta, custom IDs, or LZMA2 not last) are
  refused with `UnsupportedFilter`; the chain filters are not implemented.
- **No `.lzma` format.** Only `.xz` Streams are decoded; the legacy 13-byte
  `.lzma` header and its size/EOPM modes are out of scope.
- **Four Checks.** Reserved Check IDs are rejected (`UnsupportedCheck`) rather
  than decoded with a warning, and the four defined Checks are always verified.
- **LZMA2 property range.** `lc + lp <= 4` with `lc, lp, pb <= 4`; the wider
  `.lzma` property range is not accepted inside LZMA2 (the format forbids it).
- **Dictionary cap.** A `Reader` refuses a Block whose declared dictionary
  exceeds its `Buffer(dict_len)`; `xz -9` (64 MiB) needs
  `Buffer(64 * 1024 * 1024)` or the one-shot `decompress`, whose history is
  the caller's target.

## Testing and benchmarks

`just test` runs the unit tests: the hand-composed minimal streams (the
32-byte empty Stream for each Check, the `"Hello\nWorld!\n"` Stream for each
Check, multi-Stream and padding cases), the curated XZ Utils 5.8.4
`tests/files` good, bad, and unsupported `.xz` vectors committed as base64
under `src/xz/testdata/`, the LZMA2 raw chunk probes, the reset state
machine, and the streaming reader's lifecycle contracts. Every decode test
pre-fills its target with the sentinel cycle and checks that the bytes past
the decoded length are untouched.
`just fuzz 1M` runs the fuzz targets (safe only): the golden corpus, strict
prefixes, mutations, the one-shot/Reader differential, random reader
operations, the range decoder and LZMA2 chunks, and the container parser.
`just xz-oracle` cross-checks decode against the pinned `xz` CLI and Python's
`lzma` module: presets, Check matrix, dictionary and property corners,
multi-block and multi-Stream files, the committed fixtures, and a corruption
and truncation battery.
`just bench` does not cover xz yet.

## License

MIT, like the rest of the repository. The vendored fixtures and the
reference behaviour are attributed in [`THIRD_PARTY.md`](../../THIRD_PARTY.md).
