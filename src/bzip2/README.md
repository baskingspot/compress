# bzip2

bzip2 for Zig: a complete decoder — the stream header, the block-sorting
pipeline (RLE1, the Burrows-Wheeler transform, move-to-front coding with RLE2,
and Huffman coding), the block and stream checksums, and randomized blocks —
as one-shot `decode.decompress` over caller-owned buffers and a streaming
`Reader` over `std.Io`. This is the `compress.bzip2` namespace; it imports only
`std` and `fastmem`, and it allocates nothing.

The bzip2 format has no official published specification. The contract is the
reference implementation, libbzip2 1.0.8 (permissive license); Joe Tsai's
format document is the descriptive companion. Tests cite the reference source
by file and line and Tsai's sections.

The namespace is `{decode, Reader}` today: the decoder first, with the encoder
(`encode` and `Writer`) as the other two names to come.

## Usage

One-shot decode over buffers you own. The format records no decoded length, so
`target` is a cap:

```zig
const std = @import("std");
const bzip2 = @import("compress").bzip2;

fn decode(gpa: std.mem.Allocator, stream: []const u8, out: *std.Io.Writer) !void {
    const plain = try gpa.alloc(u8, 1024 * 1024); // a cap; bzip2 records no size
    defer gpa.free(plain);
    const n = try bzip2.decode.decompress(stream, plain);
    try out.writeAll(plain[0..n]);
}
```

`decompress` keeps its 3,637,440-byte state on the stack. To keep it off the
thread, place a `bzip2.decode.Buffer` in static or heap storage and call
`decompressBuffered(stream, plain, &buffer)`.

Streaming, through the `std.Io` interfaces. The buffer is 3,637,440 bytes:
keep it in static or heap storage.

```zig
fn decompressTo(gpa: std.mem.Allocator, in: *std.Io.Reader, out: *std.Io.Writer) !void {
    const buffer = try gpa.create(bzip2.Reader.Buffer);
    defer gpa.destroy(buffer);
    var r: bzip2.Reader = .init(in, buffer);
    _ = try r.reader.streamRemaining(out); // on ReadFailed, r.err says why
}
```

`bzip2.Reader.streamAll(in, out, &buffer)` decodes every stream in `in` in one
call; `just example bzip2 decode FILE.bz2 > FILE` runs the example CLI.

## API

```text
const bzip2 = @import("compress").bzip2; // two names: `decode`, `Reader`

// One-shot decode: one stream, header through last byte. `target` is a cap;
// the return value is the decoded length. Its state rides the stack.
bzip2.decode.decompress(source: []const u8, target: []u8) DecompressError!usize
// The same decode with its state in a `Buffer` you place (3,637,440 bytes,
// no initialization needed; its contents are unspecified after a call).
bzip2.decode.decompressBuffered(source: []const u8, target: []u8, buffer: *Buffer) DecompressError!usize
bzip2.decode.Buffer = struct { tt, unzftab, cftab, limit, base, perm, len, selectors, mtf, in_use, min_lens, state };
// The buffered decode, also returning the stream's length in `source`
// (through its last byte, so `source[source_len..]` is whatever followed it).
bzip2.decode.decompressCounted(source: []const u8, target: []u8, buffer: *Buffer) DecompressError!Decompressed
bzip2.decode.Decompressed = struct { target_len: usize, source_len: usize };
bzip2.decode.max_block_size: usize = 900_000       // 100000 * 9 BWT symbols
bzip2.decode.max_block_expansion: usize = 46_620_000 // worst RLE1 output, level 9
bzip2.decode.DecompressError = error{
    BufferTooSmall,      // `target` cannot hold the decoded stream
    // stream framing:
    Truncated,           // the input ended before the stream did
    BadHeader,           // `BZh[1-9]` violated
    BadBlockMagic,       // a 48-bit block or end marker is not one of the two
    // block header and trees:
    BadSymbolMap,        // nInUse == 0
    BadTreeCount,        // nGroups is outside 2..6
    BadSelectorCount,    // nSelectors == 0
    BadSelector,         // selector value >= nGroups, or the list is exhausted
    BadCodeLength,       // a code length leaves 1..20
    BadHuffmanCode,      // a bit pattern is outside the code-length table
    // symbols, BWT, and RLE:
    BadRunLength,        // an RLE2 run exceeds the reference's 2 MiB guard
    BlockOverflow,       // the block symbol count reaches 100000 * level
    BadOrigPtr,          // origPtr outside the block (or its early bound)
    BadBwt,              // the inverse-BWT tables or walk are out of bounds
    BadRle,              // RLE1 is missing its run-length count byte
    // checksums:
    WrongBlockChecksum,  // a block's CRC-32/BZIP2 does not match
    WrongStreamChecksum, // the combined stream CRC does not match
};

// Streaming decode: one `Reader` decodes one stream. You own the `Buffer`,
// which is the block workspace the one-shot decode uses.
bzip2.Reader.Buffer = bzip2.decode.Buffer // 3,637,440 bytes
bzip2.Reader.init(input: *Io.Reader, buffer: *Buffer) Reader
    // consume through `&r.reader`; `r.err: ?Error` holds the cause after ReadFailed
bzip2.Reader.Error = error{
    // every DecompressError name except BufferTooSmall, plus:
    StreamTooLong,   // a contiguous read larger than the serving region can hold
    ReadFailed,      // the Io.Reader error; the cause is in `r.err`
    EndOfStream,     // the Io.Reader end, reported after the stream's last byte
};

// One-call pump: decode every stream in `in`. It returns the bytes written to
// `out` and reports only the coarse ReadFailed; drive a `Reader` for the cause.
bzip2.Reader.streamAll(in: *Io.Reader, out: *Io.Writer, buffer: *Buffer)
    error{ ReadFailed, WriteFailed }!usize
```

`decompress` and `decompressCounted` use the same state; `decompress` is the
convenience form and puts `Buffer` on the stack. `Buffer` is also the type
behind `Reader.Buffer`, so a streaming caller's buffer and a one-shot caller's
buffer have the same size and layout.

## Behavior

- **Buffers.** You own every buffer; nothing is allocated, freed, or retained,
  and no function takes an allocator. `decompress` writes only into `target`,
  leaves the bytes past the returned length untouched, and returns
  `error.BufferTooSmall` before any write that would pass the end. The decoded
  size is not recorded in the stream: a block expands by at most 259/5 of its
  900,000-symbol level-9 capacity, 46,620,000 bytes (`max_block_expansion`),
  and a stream can hold any number of blocks, so `target` is the caller's cap.
- **Levels.** The stream header names a block capacity of 100,000 to 900,000
  symbols (level 1 to 9); every level is decoded by the same code, with the
  block symbol cap taken from the header.
- **Checksums.** Each block verifies CRC-32/BZIP2 over its decoded bytes and
  folds the block CRC into the stream's combined CRC (`rotl32(combined, 1) ^
  block_crc`); the footer's combined CRC is checked at the end. A one-shot
  decode returns an error rather than a short stream; a `Reader` serves block
  bytes as it goes, so its output is unverified until the stream ends cleanly.
- **Randomized blocks.** The format's randomization bit is accepted: a block
  with the bit set has each inverse-BWT byte unmasked with libbzip2's
  `rNums[512]` schedule before RLE1 expansion. Modern encoders write the bit
  as zero.
- **Degenerate trees.** The Huffman decode tables are built exactly as
  libbzip2 builds them, and decode only errors where the reference errors: an
  incomplete or over-subscribed tree can still decode the bit patterns that
  stay inside its symbol set. A pattern that resolves outside the declared
  alphabet is `BadHuffmanCode`.
- **Selectors.** More than 18,002 selectors are read and their unary codes
  validated, then the count is clamped to 18,002; extra selectors are ignored.
  A selector value at or past `nGroups`, or a selector list that runs out
  before the end-of-block symbol, is `BadSelector`.
- **Non-reversible BWT.** A hand-built stream whose BWT is not a permutation
  still decodes the reference way: the walk emits exactly `nblock` bytes and
  is bounded by the block's symbol count. No bijectivity check is added.
- **Padding.** The 0..7 bits after the combined CRC are padding; their value
  is ignored, as libbzip2 ignores them. The stream ends on the byte holding the
  last CRC bit.
- **Corrupt input.** Every malformed header, block header, tree, symbol
  stream, RLE run, or checksum returns a specific error. `decompress` and
  `decompressCounted` report the first one; `Reader` reports `error.ReadFailed`
  and stores the cause in `err`. Hostile input gets error returns, never
  assertions. `target` and a failed `Reader`'s unread output are unspecified
  after an error.
- **After the stream.** `decompress` ignores whatever follows the stream's
  last byte; `decompressCounted` returns where that byte is, for a caller that
  needs the bytes after it or must refuse them. `Reader` consumes `input`
  exactly through the stream's last byte and leaves the rest unread, so the
  input position at a clean end is the next stream's first byte. A second
  stream there is not an error: `streamAll` reads it as the walk's next
  iteration, and a plain `Reader` leaves it unconsumed. Bytes that cannot begin
  a stream fail `ReadFailed` with `BadHeader` in `err`; an input that ends
  inside a header is `Truncated`. The reference CLI only warns on trailing
  garbage; this package fails closed.
- **Empty input.** Zero bytes is `Truncated` from `decompress` and a `Reader`:
  no stream began. The empty _stream_ is the 14-byte `BZh<level>` + end marker
  + zero combined CRC and decodes to zero bytes. `streamAll` treats a zero-byte
  input as the walk's clean end (zero streams), like the other codecs here.
- **Reader input.** `input` needs a buffer of at least one byte;
  `Io.Reader.fixed` always qualifies. The reader serves decoded bytes through
  the `selectors` region of its `Buffer` (18,002 bytes), one block at a time:
  a contiguous `peek` or `take` is served up to that region's room at the read
  position, and a larger request fails with `StreamTooLong`. A contiguous
  request that would have to cross a block boundary while earlier output is
  still unconsumed fails with `StreamTooLong`; ordinary streaming reads do
  not.
- **Stack.** `decompress` carries the 3,637,440-byte `Buffer` as a stack
  local, so give its thread 4 MiB or more; `decompressBuffered` and the
  `Reader` keep the same state in the caller's `Buffer` and their stacks stay
  KiB-scale. The `Reader` is used in place and not moved after `init`.

## Limitations

- **No encoder yet.** `bzip2.encode` and `bzip2.Writer` are not present; the
  decoder is complete on its own and reads anything the reference encoders
  write, levels 1 through 9.
- **No file wrapper.** The stream is the unit; concatenated streams decode
  through `Reader.streamAll` or the caller's own loop. There is no
  `bzip2recover`-style recovery from a corrupt block.
- **No heap allocation.** A caller who cannot place the 3.6 MB `Buffer` on the
  stack must supply its own storage (a static or heap-allocated
  `decode.Buffer`). There is no allocator-taking pump.

## Testing

`just test` runs the unit tests: the CRC-32/BZIP2 check values and bit reader
order, the hand-composed minimal streams (the empty stream, single-symbol
blocks, multi-block and concatenated streams), the Go standard library's
bzip2 decode vectors, the libbzip2 sample streams, and the corruption matrix
(bad header, magic, CRC, tree counts and lengths, selectors, RLE2 run and
block overflow, RLE1, origPtr, truncation at every field). Every decode checks
that no byte past the decoded length was written.
`just fuzz 1M` runs the decoder's targets (safe only): the golden corpus,
truncation, corruption, the one-shot against the reader, RLE/BWT and Huffman
bounds, the stream reader's lifecycle, and the amplification cap.
`just bzip2-oracle` cross-checks the decoder against python3's `bz2` (libbz2
1.0.8) and the `bzip2` CLI over generated shapes, truncations, and corrupted
streams. `just bench` runs the local benchmarks; local numbers are not
performance claims.

## License

MIT, like the rest of the repository. Ports and test vectors are attributed in
[`THIRD_PARTY.md`](../../THIRD_PARTY.md).
