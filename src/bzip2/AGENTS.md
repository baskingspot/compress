# Agent notes: bzip2

The bzip2 decoder. `README.md` is the user-facing contract; this file keeps
the decisions, errata, and oracle notes behind it. The research contract is
`docs/slop/research/bzip2-notes.md` (`bzip2-notes.md` below): its `D1`-`D28`
requirement rows, `T1`-`T11` divergence rows, and `OQ1`-`OQ10` questions are
cited as they appear there.

bzip2 has no official specification and no vendored text in `docs/specs/`
(`docs/specs/README.md` records the absence). The reference contract is
libbzip2 1.0.8's source; the descriptive companion is Joe Tsai's "Bzip2:
Format Specification" (2016-03-17). Citations in code and tests use:

- `C:<file>:<lines>` — the bzip2 1.0.8 source tarball (`decompress.c`,
  `huffman.c`, `bzlib.c`, `bzlib_private.h`, `compress.c`, `crctable.c`,
  `randtable.c`).
- `T §x.y` — Tsai's sections (`§2.1` bit packing, `§2.2` stream,
  `§2.2.1.1` RLE1, `§2.2.1.2` BWT, `§2.2.1.3` MTF, `§2.2.1.4` RLE2,
  `§2.2.1.5` Huffman, `§2.2.2` header, `§2.2.3` block, `§2.2.4` footer).
- `D:<file>:<line>` — dsnet/compress's `bzip2/` package, where a fixture is
  ported from it.

## Design decisions

- **Decoder first: `{decode, Reader}`.** The namespace is the decoder today;
  `encode` and `Writer` are the encoder slice's names. The barrel entry is
  `compress.bzip2` and imports only `std`, `fastmem`, and relative in-repo
  paths. Nothing allocates on any decode path.
- **One-shot surface (brotli precedent).** `decode.decompress` (stack
  `Buffer`), `decode.decompressBuffered`, `decode.decompressCounted`
  (`{ target_len, source_len }`), `decode.DecompressError`,
  `decode.Buffer`, `decode.max_block_size = 900_000`,
  `decode.max_block_expansion = 46_620_000`. `target` is a cap; the decode
  returns `BufferTooSmall` before the write that would pass it and never
  writes past the returned length.
- **The pinned buffer layout.** `decode.Buffer` is exactly the table
  `bzip2-notes.md` §5.2 pins, 3,637,440 bytes (reference `DState` + `tt` is
  3,664,144): `tt[900_000]u32`, `unzftab[256]u32`, `cftab[257]u32`,
  `limit[6][258]i32`, `base[6][258]i32`, `perm[6][258]u16`,
  `len[6][258]u8`, `selectors[18_002]u8`, `mtf[256]u8`, `in_use[4]u64`,
  `min_lens[6]u8`, and a 64-byte scalar `state` of sixteen `u32`s. Field order
  is chosen for zero padding; a comptime assert pins `@sizeOf(Buffer)`.
  `Reader.Buffer = decode.Buffer`.
- **One stream per `Reader`, exact boundary (T4, T5).** The reader consumes
  `input` through the byte holding the footer's last CRC bit and leaves the
  rest unread; padding bits are ignored (T6). `streamAll` walks consecutive
  streams at that boundary; zero bytes is the walk's clean end. Trailing bytes
  that cannot begin a stream fail `ReadFailed` with `BadHeader` (a truncated
  header prefix like `B` is `Truncated`); there is no `BadStreamStart` name.
  `decompress` ignores trailing bytes; `decompressCounted` reports the exact
  source length. Zero-byte input is `Truncated` for `decompress` and
  `Reader`; the 14-byte empty stream decodes to zero bytes.
- **Randomized blocks are accepted (T2, OQ2).** The decoder implements the
  `BZ_RAND_UPD_MASK` / `BZ_RAND_MASK` schedule over `BZ2_rNums[512]`
  (`C:bzlib_private.h:129-149`, `C:randtable.c:26`) per BWT byte before RLE1,
  reset per block. No `RandomizedUnsupported` name; the encoder (later slice)
  always writes 0.
- **Degenerate Huffman trees: the reference tables with a safe bound (T3,
  OQ3).** `limit`/`base`/`perm` are built with the exact
  `BZ2_hbCreateDecodeTables` algorithm (`C:huffman.c:170-200`) and decode
  with `GET_MTF_VAL`'s loop (`C:decompress.c:74-102`), including the `zn > 20`
  cap and signed `zvec - base[zn]`. The decode additionally requires
  `0 <= zvec - base[zn] < alpha_size` so a `perm` slot outside the declared
  alphabet can never be read. With the exact table construction that index is
  provably always below `alpha_size` when `zvec <= limit[zn]` (the range size
  at length `n` is the number of symbols of length ≤ n), so the bound is
  defense-in-depth and rejects nothing the reference accepts; the reference's
  own `>= BZ_MAX_ALPHA_SIZE` check is weaker. Incomplete and over-subscribed
  trees that stay inside their symbol set decode as libbzip2 does (dsnet
  `PrefixTrees1`/`PrefixTrees2` outputs pinned); an invalid pattern is
  `BadHuffmanCode` (dsnet `PrefixTrees3`).
- **Error vocabulary (OQ8, note §5.5).** `DecompressError` is the note's table
  without `RandomizedUnsupported` (randomization is accepted): `BufferTooSmall`,
  `Truncated`, `BadHeader`, `BadBlockMagic`, `WrongBlockChecksum`,
  `WrongStreamChecksum`, `BadSymbolMap`, `BadTreeCount`,
  `BadSelectorCount`, `BadSelector`, `BadCodeLength`, `BadHuffmanCode`,
  `BadRunLength`, `BlockOverflow`, `BadOrigPtr`, `BadBwt`, `BadRle`.
  `Reader.Error` is those names minus `BufferTooSmall`, plus `StreamTooLong`,
  `ReadFailed`, `EndOfStream`. Comptime blocks pin both vocabularies against
  the README list.
- **Literal port decisions.** `nSelectors > 18002` is read in full, each
  unary selector validated, stored in the first 18002 slots, and clamped
  (T10, `C:decompress.c:291-306`); a malformed selector past 18002 is still
  rejected. `origPtr` is checked against `10 + 100000*level` early and against
  `nblock` after EOB (`C:decompress.c:263-264,497-498`). RLE2's `N >= 2 MiB`
  guard matches `C:decompress.c:390-396`; the block symbol cap is
  `100000*level` (`C:decompress.c:358,408-427`). RLE1 accepts counts 0..255
  (4..259 bytes), rejects a block ending after four equal bytes with no count
  byte (`BadRle`), and never emits a partial run over an error. A
  non-reversible BWT is accepted with the walk bounded by `nblock` (T11).
  `BadBwt` guards the `unzftab`/`cftab`/`tPos` invariants the reference checks
  (`C:decompress.c:500-522`); they are unreachable through the decoder's own
  bookkeeping (sum of `unzftab` is `nblock` by construction, and every
  `tt[i] >> 8` is below `nblock`), kept as a defensive refusal.
- **Streaming architecture.** The `Reader` decodes one block's entropy layers
  into the shared `Buffer` when the serving region is drained, then expands
  RLE1 lazily across fills into the serving region — the `selectors` array
  (18,002 bytes) of `Buffer`, which the entropy layers no longer need while a
  block's bytes are being served. No 46 MB expansion buffer is allocated. Block
  CRC is folded as bytes are emitted and checked when the block's expansion
  completes; the combined CRC is checked when the footer is read, after the
  last block's bytes have been served. A contiguous `peek`/`take` cannot cross
  a block boundary while earlier output is unconsumed (the shared serving
  region), and `rebase` reports `StreamTooLong` rather than spinning.
- **The bit reader is MSB-first and strict.** `bits.BitReader` refuses reads
  the input cannot satisfy (`Truncated`), never assembles values from
  zero-padding, and tracks an absolute `u64` bit position so a 32-bit target
  cannot wrap (`probe32` precedent). The stream end is the byte holding the
  last CRC bit (`(bit_pos + 7) / 8`); the reader hands that byte boundary back
  to the input exactly.

## Layers

| file | contents |
|---|---|
| `common.zig` | format constants (`max_alpha_size`, `max_code_len`, `n_groups`, `group_size`, `max_selectors`, block magics, `max_block_size`, `max_block_expansion`) and `rNums[512]` |
| `crc32.zig` | CRC-32/BZIP2 (`0x04C11DB7`, MSB-first, init/xorout `0xFFFFFFFF`), incremental checksum state, combined-CRC fold |
| `bits.zig` | MSB-first `BitReader` over a slice: `take`, `attach`, `loadedBytes`, `bytesConsumed`; `error.Truncated` on starvation |
| `buffer.zig` | the 3,637,440-byte `Buffer` and its 64-byte `State`, comptime size check |
| `frame.zig` | stream header, 48-bit block/end magic dispatch, block header fields, symbol map, selector tables, code-length tables, Huffman table build |
| `huffman.zig` | `BZ2_hbCreateDecodeTables` port and `GET_MTF_VAL`'s symbol decode through the generic bit source |
| `block.zig` | MTF/RLE2 symbol stream into `tt`, RLE1 expansion state machine, randomized mask, block CRC and combined fold |
| `bwt.zig` | `cftab`/`tt` link construction and the inverse-BWT walk setup |
| `decode.zig` | the one-shot `decompress`/`decompressBuffered`/`decompressCounted`, `DecompressError`, `Decompressed`, `max_block_size`, `max_block_expansion`, `Buffer` re-export |
| `Reader.zig` | `Io.Reader` over one stream, `Reader.Buffer`, `Reader.Error`, `streamAll`, `StreamBits` over the input, lazy RLE1 serving |
| `golden.zig` | hand-composed minimal streams, ported Go/dsnet vectors and fixtures, shared assertions |
| `oracle.zig` | the decode harness behind `just bzip2-oracle` |
| `fuzz.zig` | the decoder fuzz targets |

## Divergence register (T-rows)

- **T1 (no spec).** Followed: no vendored spec; libbzip2 1.0.8 is the
  contract, Tsai descriptive; citations use `C:` and `T §`.
- **T2 (randomization).** Accepted per reference (`BZ2_rNums[512]`). Go and
  dsnet reject the flag; our decoder matches libbzip2. The fixture is
  hand-built (no bzip2-0.1 output committed) and verified against Python
  `bz2`.
- **T3 (degenerate trees).** Reference table construction; the `alpha_size`
  bound rejects nothing the reference reaches (see Design decisions). No
  accepted-stream divergence found; dsnet's three `PrefixTrees` vectors are
  pinned.
- **T4 (trailing/concatenation).** One stream per `Reader` at the exact
  boundary; `streamAll` walks; trailing non-stream bytes fail `BadHeader`
  (header prefixes fail `Truncated`). `decompress` ignores trailing;
  `decompressCounted` reports the boundary.
- **T5 (empty).** Zero input is `Truncated`; the 14-byte empty stream decodes
  to zero bytes; `streamAll` treats empty input as zero streams.
- **T6 (padding).** Nonzero padding bits are ignored on decode; the stream
  ends at the byte boundary. Pinned by dsnet `JunkPadding`.
- **T7 (magic classification).** Bad stream header is `BadHeader`; bad
  48-bit block/end magic is `BadBlockMagic`; CRC mismatches are the two
  checksum names.
- **T8 (RLE1 count range).** Counts 0..255 accepted (4..259 bytes); a block
  ending after four equal bytes without a count byte is `BadRle`.
- **T9 (BWT tie order).** Encoder-side; not in this slice.
- **T10 (nSelectors past 18002).** Read all, validate all, clamp to 18002;
  pinned by dsnet `MaxTreeSels` (32767 selectors).
- **T11 (non-reversible BWT).** Accepted; walk bounded by `nblock`; pinned by
  dsnet `NonReversibleBWT` (404 × `a`).

## Findings

- `BadBwt` is defensive: with `nblock <= 900_000` and every emitted symbol
  counted in `unzftab`, the reference's `unzftab`/`cftab`/`tPos` checks cannot
  fail from stream bytes; the walk's `tPos` bound holds for every index the
  link build produces. The error name stays in the vocabulary.
- An incremental CRC state cannot be shared with `std.hash.crc`: bzip2's
  parameterization is the MSB-first CRC-32/BZIP2 (`0x04C11DB7`, check
  `0xFC891918`), while `std.hash.crc.Crc32` is reflected ISO-HDLC. The kernel
  lives in `src/bzip2/crc32.zig`.
- The serving region is the `selectors` array: the pinned `Buffer` has no
  separate output staging field, and `selectors` is free once a block's
  entropy layers finish. A contiguous `peek` across a block boundary while
  earlier bytes are unconsumed is `StreamTooLong`. `rebase` copies the
  unconsumed bytes with `fastmem.copy` when the ranges are disjoint and
  `fastmem.move` when they overlap; that is also what keeps the aarch64 SVE
  `copyEntry` linked in binaries that otherwise only call `fastmem.move`
  (the V3 build's `splitMoveEntry` references the mid-block label defined in
  `copyEntry`).
- An exact target cap can end in the middle of RLE1's count-byte state: the
  count byte emits no byte of its own, so `block.emit` still consumes it when
  the target is full (a zero count completes the block on the exact cap).
  Pinned by the `AAAA` + count 0 vector (`rle1_2`) at a 4-byte target.
- Go's issue-8363 vector ends inside the symbol stream before the 50-symbol
  selector group runs out; the strict reader reports `Truncated` (as
  libbzip2's EOF does), while Go's zero-padding reaches its selector error.
  The oracle asserts our class and the reference's refusal.

## Testing

`just test` runs the unit tests; `just bzip2-oracle` the decode conformance
rows; `just fuzz 1M` the fuzz targets. Every decode test uses
`internal.sentinel` for the overrun check and cites the reference source or
Tsai section it validates. Fixture provenance is recorded in `golden.zig`'s
header and in `THIRD_PARTY.md`.
