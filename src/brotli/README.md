# brotli

Brotli ([RFC 7932][rfc7932]) in pure Zig: a complete decoder — the stream
header, the meta-block ladder, the canonical prefix codes in both tree forms,
the block-switch and context-modeling layers, and the format's built-in static
dictionary with its 121 word transforms — plus encoders at the reference's
`q0` through `q11` classes, and `std.Io` streaming forms of both. It is the
codec behind the `br` HTTP content encoding. This is the `compress.brotli`
namespace; it imports only `std` and `fastmem`. The decoder and the `q0`-`q3`
encoders allocate nothing; the `q4`-`q11` encoders allocate their working
state from a caller-provided allocator and free it by the time `compress`
returns or the writer finishes.

The format is vendored at `docs/specs/rfc7932-brotli.txt`; `§` cites
in this directory are sections of that file.

The namespace is exactly `{Reader, Writer, encode, decode}`: one-shot
`brotli.encode.compress` and `brotli.decode.decompress`, and the streaming
`brotli.Writer` and `brotli.Reader`. The decoder came first and is the fuller
surface; the encoder implements the reference's `q0` through `q11` classes.

## Usage

One-shot decode over buffers you own. The format records no decoded length, so
`target` is a cap:

```zig
const std = @import("std");
const brotli = @import("compress").brotli;

fn decode(gpa: std.mem.Allocator, stream: []const u8, out: *std.Io.Writer) !void {
    const plain = try gpa.alloc(u8, 1024 * 1024); // a cap; brotli records no size
    defer gpa.free(plain);
    const n = try brotli.decode.decompress(stream, plain);
    try out.writeAll(plain[0..n]);
}
```

`decompress` keeps its 2.6 MiB state on the stack. To keep it off the
thread, place a `brotli.decode.Buffer` in static or heap storage and call
`decompressBuffered(stream, plain, &buffer)`.

Streaming, through the `std.Io` interfaces. The default buffer is about
18.6 MiB: keep it in static or heap storage.

```zig
fn decompressTo(out: *std.Io.Writer, in: *std.Io.Reader) !void {
    var buffer: brotli.Reader.DefaultBuffer = undefined;
    var r: brotli.Reader = .init(brotli.Reader.default_window_wbits, in, &buffer);
    _ = try r.reader.streamRemaining(out); // on ReadFailed, r.err says why
}
```

`brotli.Reader.streamAll(brotli.Reader.default_window_wbits, in, out, &buffer)`
decodes every stream in `in` in one call; `just example brotli decode FILE.br

> FILE` runs the example CLI.

## API

```text
const brotli = @import("compress").brotli; // two names: `decode`, `Reader`

// One-shot decode: one stream, header through last byte. `target` is a cap;
// the return value is the decoded length. Its state rides the stack.
brotli.decode.decompress(source: []const u8, target: []u8) DecompressError!usize
// The same decode with its state in a `Buffer` you place (about 2.6 MiB,
// no initialization needed; its contents are unspecified after a call).
brotli.decode.decompressBuffered(source: []const u8, target: []u8, buffer: *Buffer) DecompressError!usize
brotli.decode.Buffer = struct { header: the meta-block tree region, commands: ... };
// The buffered decode, also returning the stream's length in `source`
// (through its last byte, so `source[source_len..]` is whatever followed it).
brotli.decode.decompressCounted(source: []const u8, target: []u8, buffer: *Buffer) DecompressError!Decompressed
brotli.decode.Decompressed = struct { target_len: usize, source_len: usize };
brotli.decode.DecompressError = error{
    BufferTooSmall,      // `target` cannot hold the decoded stream
    // stream header and meta-block ladder (§9.1, §9.2):
    BadWindowBits,       // WBITS is the invalid 0010001 pattern (§9.1)
    Truncated,           // the input ended before the stream did
    ReservedBit,         // the metadata block's reserved bit is set (§9.2)
    ExuberantNibble,     // MNIBBLES > 4 with an all-zero last nibble (§9.2)
    ExuberantMetaNibble, // MSKIPBYTES > 1 with an all-zero last byte (§9.2)
    BadPadding,          // nonzero fill bits where the format requires zeros (§9.2)
    // prefix codes (§3.4, §3.5):
    SimpleHuffmanAlphabet, // a simple code's symbol is at or past the alphabet size
    SimpleHuffmanSame,     // a simple code repeats a symbol
    BadCodeLengthCode,     // the code-length code is not a complete prefix code
    BadHuffmanCode,        // a code-length sequence breaks §3.5's rules
    // block types and the meta-block length (§6, §9.3):
    BadBlockLength,      // the meta-block length accounting (§9.3)
    // context maps (§7.3):
    ContextMapRepeat,    // a context map's zero-run overruns the map
    // distances and the dictionary (§4, §8):
    BadDistance,         // a special distance code resolves to zero or less
    BadTransform,        // a transform id above 120, or a word the transform empties
    BadDictionary,       // a dictionary reference's word length is outside 4..24
};

// Streaming decode: one `Reader` decodes one stream. You own the `Buffer`,
// which holds the sliding window and the meta-block trees.
brotli.Reader.Buffer(comptime window_wbits: usize) type
    // { ring: [(1 << window_wbits)]u8, header: the meta-block tree region };
    // window_wbits is 10..24
brotli.Reader.default_window_wbits: usize // 24: the format's maximum
brotli.Reader.DefaultBuffer // Buffer(24): about 16.7 MiB
brotli.Reader.init(comptime window_wbits: usize, input: *Io.Reader,
    buffer: *Buffer(window_wbits)) Reader
    // consume through `&r.reader`; `r.err: ?Error` holds the cause after ReadFailed
brotli.Reader.Error = error{
    // every DecompressError name except BufferTooSmall, plus:
    WindowTooLarge,  // the stream's WBITS is above `window_wbits` (§9.1)
    BadStreamStart,  // the walk found bytes that cannot begin a stream
    StreamTooLong,   // a contiguous read larger than the buffer can hold
    ReadFailed,      // the Io.Reader error; the cause is in `r.err`
    EndOfStream,     // the Io.Reader end, reported after the stream's last byte
};

// One-call pump: decode every stream in `in`. It returns the bytes written to
// `out` and reports only the coarse ReadFailed; drive a `Reader` for the cause.
brotli.Reader.streamAll(comptime window_wbits: usize, in: *Io.Reader, out: *Io.Writer,
    buffer: *Buffer(window_wbits)) error{ ReadFailed, WriteFailed }!usize
```

## Encoding

`brotli.encode` (one-shot) and `brotli.Writer` (streaming) are the encoder's
two names. The implemented classes are the reference's `q0` through `q11`:
the two fragment compressors, the quickly hashers with static or trivial
trees, the block-splitting greedy encoder, the chain-hasher qualities with
context modeling, and the optimal-parse zopfli qualities with clustered
block splitting and context maps. `q0`-`q3` are zero-allocation and take a
caller-owned `Buffer` for the streaming form; `q4`-`q11` allocate their
working state from `Options.allocator` (required at those levels) and free it
by the time the call returns — or in `Writer.finish` / `Writer.deinit`.

```text
const brotli = @import("compress").brotli; // the encoder's two names: `encode`, `Writer`

// The compression classes, named by the reference's quality numbers.
brotli.encode.Level = enum(u8) {
    @"0" = 0, @"1" = 1, @"2" = 2, @"3" = 3,
    @"4" = 4, @"5" = 5, @"6" = 6, @"7" = 7, @"8" = 8, @"9" = 9,
    @"10" = 10, @"11" = 11,
};
brotli.encode.Level.fromInt(number: u8) ?Level
    // the level for a numeric quality 0..11, or null above 11; a literal
    // needs no conversion
brotli.encode.Options = struct {
    level: Level = .@"3",                 // `.{}` is quality 3
    allocator: ?std.mem.Allocator = null, // required for q4..q11; q0..q3 allocate nothing
};
    // `.{}` is quality 3: the existing bytes and speed are preserved.
    // q4..q11 return AllocatorRequired when allocator is null.

brotli.encode.Error = error{ BufferTooSmall, AllocatorRequired, OutOfMemory };
// One-shot encode: one stream, header through last byte. `target` is a cap;
// the return value is the compressed length.
brotli.encode.compress(source: []const u8, target: []u8, options: Options) Error!usize
    // BufferTooSmall: `target` cannot hold the stream
    // AllocatorRequired: q4..q11 with no allocator
    // OutOfMemory: a q4..q11 allocation failed
brotli.encode.maxCompressedLength(input_len: usize) usize
    // input_len + 5 * (input_len >> 14) + 7 — the worst case over q0..q11:
    // a meta-block that does not shrink is stored uncompressed, and every
    // meta-block but the last holds at least one full input block, so at
    // most five bytes of header land per 16 KiB
// Streaming encode: one `Writer` writes one stream; `finish` is required.
// You own the `Buffer`: the history ring, the hash table, the delayed
// commands, the tree-build scratch, and the I/O windows for q0..q3 (the
// fragment classes reuse those regions for their own scratch). At q4..q11 the
// encoder state is allocated from `Options.allocator` at `init` (q10/q11 also
// allocate per-input-block and per-meta-block working buffers as they
// encode); the `Buffer` supplies the input staging and output window. An
// allocation failure inside an Io.Writer call surfaces as WriteFailed and
// poisons the writer.
brotli.Writer.Buffer(comptime window_wbits: usize) type
    // { ring: [(1 << (lgwin + 1)) + 16384]u8 — the reference's ring (twice
    //   the window, so a match at the window bound is resident) plus a
    //   16-KiB mirror of its first bytes; hash: [1 << 16]u32 — the q3 bucket
    //   table (the fragment classes use it as their fragment table);
    //   commands: [16384]Command — the 0x2FFF budget plus one input block's
    //   worth (reused as the q1 command/literal buffers); scratch: the
    //   tree-build region (reused as the fragment arena); staging:
    //   [16384]u8, the input block; out: [65536]u8, the compressed-output
    //   window }; window_wbits is 10..24
brotli.Writer.default_window_wbits: usize // 22: the reference encoder library's own default
brotli.Writer.DefaultBuffer // Buffer(22): 9,097,172 bytes (about 8.7 MiB)
brotli.Writer.init(comptime window_wbits: usize, output: *Io.Writer,
    buffer: *Buffer(window_wbits), options: encode.Options)
    error{ AllocatorRequired, OutOfMemory }!Writer
    // write through `&w.writer`, then call `finish`; q4..q11 allocate here
brotli.Writer.writer: Io.Writer
brotli.Writer.finish(w: *Writer) Io.Writer.Error!void
    // writes the last meta-block; the stream is incomplete without it;
    // frees the q4..q11 working state on every return path
brotli.Writer.deinit(w: *Writer) void
    // frees the q4..q11 working state for a writer abandoned or failed
    // before `finish`; a no-op after `finish` and for q0..q3
brotli.Writer.streamAll(comptime window_wbits: usize, in: *Io.Reader, out: *Io.Writer,
    buffer: *Buffer(window_wbits), options: encode.Options)
    error{ ReadFailed, WriteFailed, AllocatorRequired, OutOfMemory }!usize
```

The quality scale is the reference's, `q0` through `q11`:

- `q0`: one-pass fragment compressor (a snappy adaptation) — implemented.
- `q1`: two-pass fragment compressor — implemented.
- `q2`: quickly hasher with precomputed static entropy codes — implemented.
- `q3`: quickly hasher with fresh trivial trees — implemented; the default.
- `q4`: quickly hasher `H4` (or `H54` when the size hint is at least 1 MiB)
  with greedy block splitting, histogram RLE optimization, and trivial
  context maps — implemented.
- `q5`: context modeling (static maps) with the `H58`/`H68` tag-filtered
  chain hashers (or `H40` for windows up to 16 bits) — implemented.
- `q6`-`q9`: the same stack with longer chains: `H41` (q7/q8), `H42` (q9),
  `H5`/`H6` (q7-q9); q7 admits the 3-context map, q9 raises `lgblock` to
  `min(18, lgwin)` above a 16-bit window and widens the sparse-search spree
  to 512 bytes — implemented.
- `q10`: the optimal-parse encoder: the `H10` binary-tree hasher, zopfli
  dynamic programming with one start candidate and 150-byte copy limit, the
  high-quality block splitter (3 refinement iterations plus histogram
  clustering), clustered literal and distance context maps in UTF8 or SIGNED
  mode, the `NPOSTFIX`/`NDIRECT` distance-parameter search, and the full
  static-dictionary LUT with all transforms — implemented.
- `q11`: the same stack with five start candidates, a 325-byte copy limit,
  two zopfli passes (literal costs, then the command histogram model), a
  64-byte short-match lookback, and 10 splitter iterations — implemented.

`encode.Level` carries all twelve tags `q0`-`q11`; `Level.fromInt` returns
`null` only above 11.

The one-shot is byte-identical to the pinned CLI's file form at `brotli -q N`
for every quality `N` in 0..11 — the window sized to the input, which is the
CLI's own automatic-window rule (the smallest `lgwin` in 10..24 whose
`(1 << lgwin) - 16` window holds the whole input), with the CLI's 512-KiB
read loop and size hint. At `q0` and `q1` the stream header's window is forced
to at least 18 (`max(lgwin, 18)`), so the empty input is the single byte `33`
and a one-byte input is `03 00 80 41 03`; `q2` through `q11` keep the
automatic window (`a1 01` for empty). The pin is asserted per row by the
oracle, over every conformance shape, the corpus shapes, the empty input, the
small-window and ≥1-MiB hasher branches, and a size ladder of 22 boundaries
(the window steps, the meta-block cadence, and their neighbours); two runs of
the same input are identical. The Go port diverges from the C at `q0`-`q4`
and on the large-file `H6` branch, so the C is the port's algorithm source of
record. A `Writer` flushes at its own buffer boundaries, so its streams are
valid-stream, not byte-pinned: the pinned CLI, the Go port, and this
package's decoder all decode them. At `q0` and `q1` the `Writer` processes its
16-KiB staging blocks through the fragment compressor and forces the header
window to at least 18 as well. At `q4`-`q9` the one-shot sets the size hint
to the input length (capped at `1 << 30`) and picks the hasher by quality,
window, and hint; the `Writer` has no size hint, so its stream is valid but
not byte-pinned. `q10` and `q11` select `H10` regardless of the hint; the
one-shot's stream is byte-pinned to the CLI's file form across the branch
matrix (8 KiB, 64 KiB prose and words, the RFC text, ≥1 MiB mixed and prose,
empty, random, and boundary sizes), while the `Writer` streams are
valid-stream-only as at every quality.

The pin is the CLI, and the CLI's file form is not always the reference
*library*'s one-shot. Two corners, both the CLI's, both followed here:

- **Empty input.** `BrotliEncoderCompress` returns the two-byte `06`
  shortcut; the CLI's file form writes the window header plus the empty last
  meta-block (`a1 01`).
- **Sizes that are a positive multiple of 512 KiB.** The CLI reads through a
  512-KiB buffer and calls the streaming encoder with PROCESS until a read
  hits end-of-file; a read that returns exactly the requested count does not
  hit EOF, so such an input is processed to its last byte as non-final and the
  stream ends with the empty ISLAST+ISLASTEMPTY meta-block. The library's
  one-shot hands the whole input to FINISH, which puts ISLAST on the last data
  meta-block — a different stream (and a byte shorter) for the same bytes.

## Behavior

- **Buffers.** You own every buffer. `q0`-`q3` and the decoder allocate
  nothing; `q4`-`q11` allocate their working state from `Options.allocator`
  and free every allocation before `compress` returns, before
  `Writer.finish` returns on every path, or in `Writer.deinit` for an
  abandoned writer. At `q4`-`q9` the setup allocation is dominated by the
  hasher table (from `0.5 MiB` at `q5`/`H40` to `32 MiB` at `q9`/`H6`, with
  `H54` `4 MiB` at `q4`), the splitter/histogram scratch (about `1.1 MiB`),
  and the command buffer (`20` bytes per `maxMetaBlockSize / 8` commands
  plus one input block's worth). At `q10` and `q11` the allocation grows:
  the `H10` hasher is `512 KiB` of buckets plus a `u32` forest of twice the
  node count — `2 * min(1 << lgwin, input_len)` nodes when the one-shot's
  input fits one input block, otherwise `2 * (1 << lgwin)` nodes (`32 MiB` at
  window 22, `128 MiB` at window 24) — and the optimal-parse path adds
  per-input-block zopfli state (16-byte nodes and float literal costs for the
  whole block, up to a 256-KiB input block; q11 also holds each position's
  match list, initially eight bytes per match), per-meta-block splitter and
  clustering scratch proportional to the meta-block (tens of MiB on a ~1 MiB
  meta-block, with the literal switch bitmap at up to 13 bytes per literal
  and up to 16,384 literal context histograms of 256 counts; hundreds of MiB
  at the 16-MiB maximum meta-block), and the clustered histograms and context
  maps for emission. All of it comes from `Options.allocator` (no hidden
  allocator), with `compress` freeing it before returning and a `Writer`
  freeing it in `finish` or `deinit`; the per-input-block zopfli arrays and
  per-meta-block splitter/clustering arrays are allocated as each block is
  encoded and freed before the next. The `Writer.Buffer` regions at
  `q4`-`q11` supply only the
  16-KiB staging block and the 64-KiB output window; the streaming state also
  allocates the history ring
  (`1 << (1 + max(lgwin, lgblock))` bytes: 8 MiB at the default window, 32 MiB
  at window 24). `decompress` writes only into `target`,
  leaves the bytes past the returned length untouched, and returns
  `error.BufferTooSmall` before any write that would pass the end. `compress`
  writes only into `target`, leaves the bytes past the returned length
  untouched, and returns `error.BufferTooSmall` when the stream would not fit;
  a target of `maxCompressedLength(input.len)` always fits. At `q4`-`q11`
  `compress` returns `error.AllocatorRequired` when `options.allocator` is
  null and `error.OutOfMemory` when an allocation fails. A `Reader` keeps
  the sliding window and the meta-block trees in the `Buffer` you give it: a
  `(1 << window_wbits)`-byte history ring — the window bound is
  `(1 << window_wbits) - 16` (§9.1) — plus the tree region. The default
  `Buffer(24)` is about 18.6 MiB; `Buffer(22)` is about 6.6 MiB. A `Writer`
  keeps the history ring (twice the window plus a 16-KiB mirror), the q3
  bucket table, the delayed commands, the tree-build scratch, and the input
  and output windows in its `Buffer`: `Writer.DefaultBuffer` is 9,097,172
  bytes, about 8.7 MiB.
- **The window.** The stream header's only field is WBITS (§9.1), a 1..7-bit
  code over 10..24 (16 is the single bit `0`); the window is
  `(1 << WBITS) - 16` bytes, 1,008 bytes to 16,777,200 (§9.1, §2).
  `Reader.Buffer(window_wbits)` fixes the cap at comptime, and a stream whose
  WBITS is above it fails `WindowTooLarge` before any meta-block byte. The
  default 24 is the format's maximum, and the measured reason is the reference
  CLI's own behavior: its pipe form emits WBITS 24 for every stream it writes
  (it cannot stat a pipe), while its file form picks 10..19 by input size. 22 —
  the reference encoder library's own default window, 4,194,288 bytes — is one
  `Buffer(22)` away and decodes the file family, at 4.7 MiB rather than 16.7.
  The pattern `0010001` — "invalid and must not be used"
  (§9.1), and reused by the reference family as the marker for its large-window
  extension — is refused with `BadWindowBits`; there is no large-window surface
  here.
- **Encoding.** The one-shot's window is the CLI's automatic one: the smallest
  `lgwin` in 10..24 whose `(1 << lgwin) - 16` bound holds the whole input, so
  the stream header records a window sized to the data; `q0` and `q1` force
  the header window to at least 18 (`max(lgwin, 18)`), as the reference does
  for its fragment classes. `q2` and `q3` share one meta-block path: a
  meta-block flushes when its delayed-symbol budget (`0x2FFF`
  literals-and-commands) is reached or when the next 16-KiB input block would
  not fit the window's meta-block bound, and one that does not shrink is
  stored uncompressed with its bytes passed through; `q2` encodes with
  static command and distance trees up to 128 commands and fresh fast trees
  above, and searches the static dictionary shallowly (one bucket per key),
  while `q3` builds fresh trivial trees and does not search the dictionary.
  `q4`-`q9` run the reference's greedy matcher over `lgblock`-sized input
  blocks (`16` below q9, `min(18, lgwin)` at q9 above a 16-bit window), split
  the literals, commands, and distances into up to 256 block types with the
  greedy entropy splitter, optimize the histogram counts for RLE, and emit
  block switches, context modes (UTF8), and context maps through
  `BrotliStoreMetaBlock`; a meta-block no longer flushes on a symbol budget,
  only on the window's meta-block bound or stream end. `q10` and `q11`
  replace the greedy matcher and splitter with the optimal-parse path: `H10`
  finds every match (short 2-byte lookback, binary-tree matches, and the full
  static dictionary), zopfli dynamic programming chooses each position's
  insert-and-copy commands (one pass at `q10`, two at `q11`), the
  high-quality splitter refines the initial histograms (3 iterations at
  `q10`, 10 at `q11`) and clusters each category's histograms, literal and
  distance contexts are clustered into their own maps (UTF8 or SIGNED chosen
  per meta-block), `NPOSTFIX`/`NDIRECT` are searched for the cheapest
  distance coding and the commands' distance prefixes recomputed, and the
  emission writes the general distance alphabet, per-type context modes, and
  both context maps.
  `q0` runs the reference's one-pass fragment compressor (98,304-byte first
  blocks, then 65,536-byte blocks merged while the sample says they fit, up
  to a 1-MiB meta-block) and `q1` its two-pass fragment compressor (128-KiB
  blocks with per-block fresh trees); neither searches the dictionary, and
  both store a block uncompressed when it does not shrink. The streaming
  `Writer` takes its window from its comptime parameter instead and flushes
  at its own input-block boundaries; `q0` and `q1` feed their 16-KiB staging
  blocks through the fragment compressors, so their streams are valid but
  not byte-pinned. `finish` writes the last meta-block, and a mid-stream
  `flush` forces the pending one out.
- **Meta-blocks.** A stream is a header plus one or more meta-blocks, each
  producing 0 to 16,777,216 bytes (§2); the caller sees only the decoded bytes
  and the stream's end, never a meta-block boundary. Metadata meta-blocks are
  skipped without touching the output, the window, or the literal context
  (their bytes are never context and never matchable, §2), and an uncompressed
  meta-block's bytes pass through. A stream ends at its last meta-block; the
  unused bits of its last byte must be zero (`BadPadding` otherwise).
- **The static dictionary.** The format folds a 122,784-byte built-in
  dictionary and 121 word transforms into distance space (§8, Appendices A and
  B): a distance beyond `min(window, produced)` is a dictionary reference, with
  no header bit and no opt-in, so every conforming decoder ships the table.
  Here it is about 120 KiB of `.rodata` — no allocation, no per-instance cost —
  and both tables are pinned in the tests by the RFC's own CRC-32 check values
  (0x5136cb04 for the dictionary, 0x3d965f81 for the transforms). A transformed
  word is built in a 38-byte scratch (§8's bound).
- **Corrupt input.** Decoding stops at the first invalid byte with an error
  from the sets above; the sizes a stream declares are checked against your
  buffers and never trusted. The format has no checksum: a corrupt stream that
  stays structurally valid decodes to different bytes silently, so "no error"
  means structurally valid, not intact — integrity is a container's job, and
  brotli has no container.
- **After the stream.** `decompress` ignores whatever follows the stream's last
  byte; `decompressCounted` returns where that byte is, for a caller that
  needs the bytes after it or must refuse them. `Reader` consumes `input` exactly through the stream's last byte and
  leaves the rest unread, so the input position at a clean end is the next
  stream's first byte. A second stream there is not an error: `streamAll` reads
  it as the walk's next iteration, and a plain `Reader` simply leaves it
  unconsumed. Bytes that cannot begin a stream fail `ReadFailed`
  (`BadStreamStart` is the cause; an input that ends inside a header is
  `Truncated`). The reference implementations fail closed on trailing bytes
  rather than warning, so there is no warn-and-continue mode.
- **Empty input.** Zero bytes is `Truncated` from `decompress` and a `Reader`:
  no stream began. The empty _stream_ is the single byte `06` and decodes to
  zero bytes. `streamAll` treats a zero-byte input as the walk's clean end
  (zero streams), like the other codecs here.
- **Stack.** The per-meta-block scratch is comptime and KiB-scale: the
  symbol lists and code lengths of a tree description, the distance-code
  tables derived from NPOSTFIX and NDIRECT, and the 38-byte transformed-word
  buffer. The one-shot's state, `decode.Buffer`, is about 2.6 MiB, nearly
  all of it the meta-block tree region: a two-level table per tree, 256
  trees per category (the format's ceiling), sized by the reference's proven
  ceiling (about 2.5 KiB per literal tree, 4.3 KiB per command tree, 3.7 KiB
  per distance tree). Only the trees a meta-block declares are written.
  `decompressBuffered` and `decompressCounted` keep it where you place it,
  so their stack stays KiB-scale; `decompress` carries it as a stack local,
  so give its threads 4 MiB or more. A `Reader` keeps the region in its
  `Buffer`, and its own stack stays KiB-scale. `compress` carries the
  per-level working arrays as its stack locals: at `q3` the 256-KiB bucket
  table, the delayed-command buffer, and the tree-build scratch — about
  600 KiB; at `q1` the 512-KiB fragment table, the command and literal
  buffers for one 128-KiB block, and the fragment arena — about 900 KiB; at
  `q0` about 150 KiB. Give encoding threads 1.5 MiB or more; a `Writer`
  keeps all of its `q0`-`q3` state in its `Buffer`. At `q4`-`q9` the working
  state is heap-allocated from `Options.allocator` at setup (the hasher
  table, the splitter histograms and block arrays, and the command buffer),
  so `compress`'s stack stays KiB-scale; the setup allocation is about
  3.5 MiB at `q4` on a 64-KiB input (`H4`), about 4.5 MiB at `q5` (`H58`),
  and about 48 MiB at `q9` on a ≥1-MiB input (`H6`'s 32-MiB table and the
  14-MiB command buffer). At `q10`/`q11` the `H10` hasher's forest is the
  bulk of the setup state (`32 MiB` at window 22, `128 MiB` at window 24,
  or `2 * min(1 << lgwin, input_len)` nodes when the one-shot input fits one
  input block), and the zopfli and splitter/clustering working arrays are
  heap-allocated from the same allocator as the meta-blocks are encoded, so
  the stack stays KiB-scale there too.
- **Reader input.** `input` needs a buffer of at least 4 bytes (the widest
  field the bit reader assembles is 24 bits); `Io.Reader.fixed` always
  qualifies. A contiguous `peek` or `take` is served up to the history ring's
  room at the read position; a larger one fails with `StreamTooLong`.

## Limitations

- **Encoder: qualities 0-11.** `q4`-`q11` require an allocator in
  `encode.Options`; `q0`-`q3` allocate nothing. The optimal-parse qualities
  are slow by design — the reference's own curve is roughly 10-30x slower
  than `q9` — and their working memory grows with the meta-block size (see
  the Buffers and Stack notes above). A `Writer` whose allocator fails
  during a write, `flush`, or `finish` reports `WriteFailed` and is poisoned;
  `compress` reports the specific `error.OutOfMemory` instead.
- **No dictionary-supplying API.** The built-in dictionary ships
  unconditionally — any stream can reference it, so there is nothing to
  configure — and a custom or shared dictionary is outside RFC 7932: a stream
  encoded with one is not an RFC 7932 stream, and its distances fail naturally.
- **No extensions.** The large-window streams the reference CLI tolerates, and
  the custom/compound dictionary surfaces, are out of scope (the RFC's own
  invalid pattern is refused; no `--large_window`-style flag exists).
- On 32-bit targets, the one-call pump counts bytes in a `usize` (inside std's
  `streamRemaining`), so more than 4 GiB through one call overflows. Drive a
  `Reader` and count in a `u64` instead.

## Testing and benchmarks

`just test` runs the unit tests: the RFC's own check values (the dictionary,
the transform table, and the three context Luts by CRC-32), the hand-built
minimal streams (the empty family, the one-command streams, the rejection
vectors), and the streams the pinned reference CLI wrote — the small text,
repeat, run, and digits inputs at five qualities, the `-w 10` ring vector,
and one 34,382-byte mixed text — each decoded byte-exact through both the
one-shot and the streaming reader, with a check on every decode that no byte
past the decoded length was written. The encoder's half: every shape round
trips through `compress` and through a `Writer` at every window class and
every implemented level, the compact per-quality CLI rows (and q2's
>128-command fresh-tree row) are byte-identical, the empty and one-byte
inputs are pinned to the CLI's own bytes per level, and a `Writer`'s forced
flush stays a valid stream. The 45-vector reference corpus is not vendored.
`just fuzz 1M` runs the fuzz targets (safe only): the decoder's corpus,
mutation, differential, and layer targets, and the encoder's round trip —
every stream `compress` or a `Writer` writes decodes back to its input, with
the guard past the decoded length untouched.
`just brotli-oracle` cross-checks both directions against the pinned reference
CLI (brotli 1.2.1 in the flake; the encoder source is identical to 1.2.0's
and the check admits 1.2.0 up) and andybalholm/brotli. Decode: the CLI's
quality sweep (eight inputs × qualities 0..11), its window, file, metadata,
and trailing-byte rows, and the Go port's own 40 streams, with the truncation
and corruption batteries asserting the references' verdicts. Encode: our
one-shot's stream is byte-identical to the CLI's file form at every
implemented quality (q0-q11) on every row — the conformance shapes, the
corpus shapes, the small-window branch (8 KiB and smaller files), the
≥1-MiB size-hint branch, and the 22-size boundary ladder (a reduced boundary
set at the slower q10/q11) — and every stream our encoder writes — one-shot
and `Writer`, every implemented quality and window — is decoded by the CLI,
the Go reference, and our own decoder.
`just bench` runs the local benchmarks; local numbers are not performance
claims.

## License

MIT, like the rest of the repository. Ports and vendored artifacts are
attributed in [`THIRD_PARTY.md`](../../THIRD_PARTY.md).

[rfc7932]: https://www.rfc-editor.org/rfc/rfc7932.txt
