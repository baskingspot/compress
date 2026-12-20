# Agent notes: bzip2

The bzip2 encoder and decoder. `README.md` is the user-facing contract; this
file keeps the decisions, errata, and oracle notes behind it. The research
contract is `docs/slop/research/bzip2-notes.md` (`bzip2-notes.md` below): its
`D1`-`D28` requirement rows, `T1`-`T11` divergence rows, and `OQ1`-`OQ10`
questions are cited as they appear there.

bzip2 has no official specification and no vendored text in `docs/specs/`
(`docs/specs/README.md` records the absence). The reference contract is
libbzip2 1.0.8's source; the descriptive companion is Joe Tsai's "Bzip2:
Format Specification" (2016-03-17). Citations in code and tests use:

- `C:<file>:<lines>` — the bzip2 1.0.8 source tarball (`decompress.c`,
  `huffman.c`, `bzlib.c`, `bzlib_private.h`, `compress.c`, `blocksort.c`,
  `crctable.c`, `randtable.c`).
- `T §x.y` — Tsai's sections (`§2.1` bit packing, `§2.2` stream,
  `§2.2.1.1` RLE1, `§2.2.1.2` BWT, `§2.2.1.3` MTF, `§2.2.1.4` RLE2,
  `§2.2.1.5` Huffman, `§2.2.2` header, `§2.2.3` block, `§2.2.4` footer).
- `D:<file>:<line>` — dsnet/compress's `bzip2/` package, where a fixture is
  ported from it.

## Design decisions

- **Four names: `{encode, Writer, decode, Reader}`.** The barrel entry is
  `compress.bzip2` and imports only `std`, `fastmem`, and relative in-repo
  paths. Nothing allocates on any codec path.
- **Encoder surface.** `encode.Level` is `enum(u8) { @"1" = 1 ... @"9" = 9 }`
  with `fromInt`; `encode.Options { level: Level = .@"9" }` (the CLI/Python
  default); `encode.Error = error{BufferTooSmall}`;
  `encode.maxCompressedLength(input_len)`; `encode.compress` (stack
  convenience) and `encode.compressBuffered`; `encode.Buffer`;
  `Writer.Buffer = encode.Buffer`; `Writer.init`, `Writer.writer`,
  `Writer.finish` (required, writes the last block, end marker, combined CRC,
  zero padding, flushes, poisons), `Writer.streamAll(in, out, buffer,
  options)`. No `BufferRequired`/`AllocatorRequired` names: the buffer is
  always caller-supplied or the documented 7.5 MiB stack local.
- **Byte parity is the contract (OQ6).** One-shot and fed-once `Writer` bytes
  equal `bzip2 -<level> -c` and Python `bz2.compress` at levels 1-9 for every
  input. Level `L` sets `blockSize100k = L`, block capacity `100000 * L`
  symbols, and `nblockMAX = 100000 * L - 19` (`C:bzlib.c:194`). The encoder
  writes the randomized bit as 0 (`C:compress.c:639-648`).
- **Block emission follows the reference's RUNNING mode.** A non-last block is
  emitted as soon as `nblock >= nblockMAX`, and the RLE1 pending run
  (`state_in_ch`/`state_in_len`) is NOT flushed at a non-last block boundary:
  it carries into the next block, and its bytes' CRC/inUse belong to the next
  block. `finish` flushes the pending run (`flush_RL`), emits the last block
  when `nblock > 0`, and always writes the footer; empty input emits the
  14-byte `BZh<level>` + end marker + combined CRC 0. Block boundaries depend
  only on the input bytes and level, never on write chunking, so a fed-once
  `Writer` matches the one-shot stream. See Findings for the reference's
  one-shot-vs-streaming corner.
- **RLE1 is the reference state machine** (`C:bzlib.c:216-329`): runs 1-3
  literal, runs 4..255 as 4 bytes + count `len-4` (`C:bzlib.c:260-284`), the
  count byte is added to `inUse`, runs cap at 255, and a pending run carries
  across chunk and block boundaries. The raw CRC register is updated per
  original byte as each pair is committed; `add_pair_to_block` and
  `flush_RL` are the only commit points.
- **The BWT sort is a faithful port of both reference paths.** `fallbackSort`
  (`C:blocksort.c:212-329`) runs when `nblock < 10000` or when `mainSort`'s
  work budget runs out; `mainSort` (`C:blocksort.c:751-1031`) with
  `mainQSort3`/`mainSimpleSort`/`mainGtU` is the other path. The budget is
  `nblock * ((workFactor - 1) / 3)` with `workFactor = 30` (CLI default;
  clamped 1..100, `C:blocksort.c:1056-1080`). Both paths must be ported
  because equal-rotation placement — which determines `origPtr` on periodic
  blocks — is not uniformly descending (see Findings, T9). The BWT last
  column itself is invariant under tie order (identical rotations have
  identical preceding bytes), so only `origPtr` depends on the exact sort.
  `BZ_N_OVERSHOOT = 34` supplies the comparison overshoot for `block` and
  `quadrant`.
- **MTF/RLE2 is the reference `generateMTFValues`** (`C:compress.c:120-231`):
  used bytes mapped ascending (`makeMaps_e`), MTF over `0..nInUse-1`, zero
  runs as RUNA/RUNB numerals of `count - 1` LSB-first, non-zero index `j` as
  symbol `j + 1`, EOB = `nInUse + 1`, symbol frequencies in `mtfFreq`.
- **Huffman tables and selectors are the reference `sendMTFValues`**:
  `nMTF < 200/600/1200/2400` → 2/3/4/5/6 trees; initial partition by
  cumulative frequency; 4 iterations of 50-symbol groups choosing the lowest
  cost with ties to the lowest tree index (`if (cost[t] < bc)`), frequency
  accumulation, and `BZ2_hbMakeCodeLengths` with maxLen 17
  (`C:huffman.c:63-148`, `C:compress.c:266-452`). `makeCodeLengths` ports the
  heap exactly — weights `(freq == 0 ? 1 : freq) << 8`, `AC` weight sum + max
  depth, strict `<` in `UPHEAP`/`DOWNHEAP`, the `(1 + weight/2) << 8` rescale
  loop — because ties change the tree shape and the bytes. Selectors are
  MTF-coded over `0..nGroups-1` and written unary (`j` ones then a zero);
  `hbAssignCodes` assigns canonical codes by length then symbol; the symbol
  map, selectors, code-length deltas, and data symbols follow
  `C:compress.c:461-598`. The slow coverage path for per-group costs is
  byte-identical to the reference's `nGroups == 6` packed fast path (the sums
  cannot carry between the packed halves; see Findings).
- **The bit writer is the reference `bsW`/`bsNEEDW`/`bsFinishWrite`**:
  MSB-first `u32` accumulator, bytes flushed from the top whenever `live >=
  8`, `bsInitWrite` only when `blockNo == 1`, `bsBuff`/`bsLive` carried across
  blocks, per-block output bytes counted from 0, and `bsFinishWrite` at the
  end marker/combined CRC flushing the remaining bits with zero padding
  (`C:compress.c:37-89`). The block's compressed bytes live in a scratch
  region of the workspace (overlaid on the BWT `ptr` array once MTF has
  consumed it) and are copied to `target`/`output` after each block.
- **`encode.Buffer` is pinned at 7,518,052 bytes** (the note's level-9
  envelope `8 * 100000 * 9 + 318,052`; reference `arr1 + arr2 + ftab +
  EState` is the same figure). Layout: `ptr[900_000]u32` (3,600,000; sorted
  order during sort/MTF, then the block output bit scratch); `work[900_034]u32`
  (3,600,136 bytes; the RLE1 block bytes with the 34-byte overshoot tail at
  offset 0, the `u16` quadrant at the even-aligned `nblock + 34` during sort,
  the `u32` `eclass` array for `fallbackSort`, and the `u16` MTF symbol list
  at the quadrant offset during `generateMTFValues`/`sendMTFValues`);
  `ftab[65537]u32` (262,148); `State` (51,532: the reference `EState`'s
  arrays — `inUse`, `unseqToSeq`, `mtfFreq`, `selector`, `selectorMtf`,
  `len`, `code`, `rfreq` — plus scalars); a 4,096-byte `staging` region for
  the `Writer`'s `Io.Writer` buffer; and a 140-byte reserve. `@sizeOf` is
  pinned by comptime asserts, as are the sub-regions' capacities (quadrant +
  block, MTF symbols, and the worst-case bit scratch all fit).
- **`Writer` uses the shared writer machinery.** `internal.writer.VTable
  (Writer, emitBlock, ending)`: `emitBlock` feeds the first `len` staged bytes
  into the encoder (emitting any completed block to `output`) and slides the
  preserved tail to the front; `flush` feeds the staged bytes and flushes
  `output` but never cuts a partial block; `ending` flushes the RLE1 run,
  emits the last block, and writes the footer/padding; `finish` is required
  and poisons the writer. `streamAll` initializes a writer over the caller's
  buffer, pumps `in.streamRemaining`, finishes, and returns the input count.
- **One-shot decode surface (brotli precedent).** `decode.decompress` (stack
  `Buffer`), `decode.decompressBuffered`, `decode.decompressCounted`
  (`{ target_len, source_len }`), `decode.DecompressError`,
  `decode.Buffer`, `decode.max_block_size = 900_000`,
  `decode.max_block_expansion = 46_620_000`. `target` is a cap; the decode
  returns `BufferTooSmall` before the write that would pass it and never
  writes past the returned length.
- **The pinned decoder buffer layout.** `decode.Buffer` is exactly the table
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
- **Randomized blocks are accepted on decode, never written on encode (T2,
  OQ2).** The decoder implements the `BZ_RAND_UPD_MASK` / `BZ_RAND_MASK`
  schedule over `BZ2_rNums[512]` (`C:bzlib_private.h:129-149`,
  `C:randtable.c:26`) per BWT byte before RLE1, reset per block. The encoder
  writes the flag as 0. No `RandomizedUnsupported` name.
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
  `ReadFailed`, `EndOfStream`. `encode.Error` is just `BufferTooSmall`.
  Comptime blocks pin the vocabularies against the README lists.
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
- **Streaming decode architecture.** The `Reader` decodes one block's entropy
  layers into the shared `Buffer` when the serving region is drained, then
  expands RLE1 lazily across fills into the serving region — the `selectors`
  array (18,002 bytes) of `Buffer`, which the entropy layers no longer need
  while a block's bytes are being served. No 46 MB expansion buffer is
  allocated. Block CRC is folded as bytes are emitted and checked when the
  block's expansion completes; the combined CRC is checked when the footer is
  read, after the last block's bytes have been served. A contiguous
  `peek`/`take` cannot cross a block boundary while earlier output is
  unconsumed (the shared serving region), and `rebase` reports `StreamTooLong`
  rather than spinning.
- **The bit reader is MSB-first and strict.** `bits.BitReader` refuses reads
  the input cannot satisfy (`Truncated`), never assembles values from
  zero-padding, and tracks an absolute `u64` bit position so a 32-bit target
  cannot wrap (`probe32` precedent). The stream end is the byte holding the
  last CRC bit (`(bit_pos + 7) / 8`); the reader hands that byte boundary back
  to the input exactly.

## Layers

| file                 | contents                                                                                                                                                                                                                |
| -------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `common.zig`         | format constants (`max_alpha_size`, `max_code_len`, `n_groups`, `group_size`, `max_selectors`, block magics, `max_block_size`, `max_block_expansion`) and `rNums[512]`                                                  |
| `crc32.zig`          | CRC-32/BZIP2 (`0x04C11DB7`, MSB-first, init/xorout `0xFFFFFFFF`), incremental checksum state, combined-CRC fold                                                                                                         |
| `bits.zig`           | MSB-first `BitReader` over a slice: `take`, `attach`, `loadedBytes`, `bytesConsumed`; `error.Truncated` on starvation                                                                                                   |
| `buffer.zig`         | the decoder's 3,637,440-byte `Buffer` and its 64-byte `State`, comptime size check                                                                                                                                      |
| `frame.zig`          | stream header, 48-bit block/end magic dispatch, block header fields, symbol map, selector tables, code-length tables, Huffman table build                                                                               |
| `huffman.zig`        | `BZ2_hbCreateDecodeTables` port and `GET_MTF_VAL`'s symbol decode through the generic bit source                                                                                                                        |
| `block.zig`          | MTF/RLE2 symbol stream into `tt`, RLE1 expansion state machine, randomized mask, block CRC and combined fold                                                                                                            |
| `bwt.zig`            | `cftab`/`tt` link construction and the inverse-BWT walk setup                                                                                                                                                           |
| `decode.zig`         | the one-shot `decompress`/`decompressBuffered`/`decompressCounted`, `DecompressError`, `Decompressed`, `max_block_size`, `max_block_expansion`, `Buffer` re-export                                                      |
| `Reader.zig`         | `Io.Reader` over one stream, `Reader.Buffer`, `Reader.Error`, `streamAll`, `StreamBits` over the input, lazy RLE1 serving                                                                                               |
| `encode_bwt.zig`     | RLE1 state machine (`feed`/`flush`/`addPair`), the cyclic BWT sort (`blockSort`: `fallbackSort` and `mainSort` with their quicksort/simple-sort/compare helpers), and `generateMtfValues`                               |
| `encode_huffman.zig` | the MSB-first bit writer (`BitWriter`), `makeCodeLengths`, `assignCodes`, the selector/table optimization loop, and the symbol-map/selectors/code-lengths/symbols serialization                                         |
| `encode.zig`         | `Level`, `Options`, `Error`, `maxCompressedLength`, `Buffer` (the 7,518,052-byte workspace and its `State`), `compress`/`compressBuffered`, block emission, stream header/footer/combined CRC/padding, the empty stream |
| `Writer.zig`         | the streaming `Io.Writer` over the encoder workspace, `Writer.Buffer`, `finish`, `streamAll`                                                                                                                            |
| `golden.zig`         | hand-composed minimal streams, ported Go/dsnet vectors and fixtures, shared assertions, encode byte pins                                                                                                                |
| `oracle.zig`         | the encode/decode harness behind `just bzip2-oracle`                                                                                                                                                                    |
| `fuzz.zig`           | the decoder fuzz targets and the encoder round-trip target                                                                                                                                                              |

## Divergence register (T-rows)

- **T1 (no spec).** Followed: no vendored spec; libbzip2 1.0.8 is the
  contract, Tsai descriptive; citations use `C:` and `T §`.
- **T2 (randomization).** Accepted on decode per reference
  (`BZ2_rNums[512]`); the encoder always writes the flag as 0. Go and dsnet
  reject the flag; our decoder matches libbzip2. The fixture is hand-built
  (no bzip2-0.1 output committed) and verified against Python `bz2`.
- **T3 (degenerate trees).** Reference table construction; the `alpha_size`
  bound rejects nothing the reference reaches (see Design decisions). No
  accepted-stream divergence found; dsnet's three `PrefixTrees` vectors are
  pinned.
- **T4 (trailing/concatenation).** One stream per `Reader` at the exact
  boundary; `streamAll` walks; trailing non-stream bytes fail `BadHeader`
  (header prefixes fail `Truncated`). `decompress` ignores trailing;
  `decompressCounted` reports the boundary.
- **T5 (empty).** Zero input is `Truncated`; the 14-byte empty stream decodes
  to zero bytes; encoding zero bytes emits that 14-byte stream; `streamAll`
  treats empty input as zero streams.
- **T6 (padding).** Nonzero padding bits are ignored on decode; the encoder
  writes zeros and the stream ends at the byte boundary. Pinned by dsnet
  `JunkPadding` and the encoder's `bsFinishWrite`.
- **T7 (magic classification).** Bad stream header is `BadHeader`; bad
  48-bit block/end magic is `BadBlockMagic`; CRC mismatches are the two
  checksum names.
- **T8 (RLE1 count range).** Counts 0..255 accepted (4..259 bytes); a block
  ending after four equal bytes without a count byte is `BadRle`. The encoder
  caps runs at 255 (count ≤ 251) and splits longer runs (`C:bzlib.c:260-284`).
- **T9 (BWT tie order).** The encoder ports both reference sorts exactly.
  The research note's blanket "equal rotations by descending start position"
  is not universally true: it holds for `"ab"*k`, `"abc"*k`, and similar
  patterns, but `"abba"*2501` (nblock 10004, `mainSort`) puts `origPtr` at
  row 3407 where descending order would put it at 5001 (the class ends at
  5001). The last-column bytes are invariant under tie order; `origPtr` is
  not, so the exact sort algorithm is the byte-parity contract.
- **T10 (nSelectors past 18002).** Read all, validate all, clamp to 18002;
  pinned by dsnet `MaxTreeSels` (32767 selectors). The encoder never emits
  more than 18,000 selectors at level 9 (nMTF ≤ 899,986, 50-symbol groups).
- **T11 (non-reversible BWT).** Accepted; walk bounded by `nblock`; pinned by
  dsnet `NonReversibleBWT` (404 × `a`).

## Findings

- **The reference's one-shot buffer API is not the CLI/Python byte pin at the
  exact block boundary.** `BZ2_bzBuffToBuffCompress` drives one
  `BZ2_bzCompress(BZ_FINISH)` call with all input; `copy_input_until_stop`
  runs in non-RUNNING mode, so when the last input byte leaves `nblock ==
  nblockMAX` the `avail_in_expect == 0` branch wins and the pending run is
  flushed into the SAME last block (one block for level-1 99,982 distinct
  bytes). The CLI (`BZ2_bzWrite`) and CPython `bz2.compress` feed `BZ_RUN`
  first; RUNNING mode emits when `nblock >= nblockMAX` regardless of input
  exhaustion, leaving the pending byte for the next block (99,981 + 1), and
  only then finishes. The research note's "one-shot == CLI" sweep missed this
  exact-boundary input. Our one-shot and `Writer` both implement the
  CLI/Python RUNNING rule (the parent's parity target), so the fast one-shot
  path matches Python and the CLI byte for byte; the 14-byte empty stream and
  all non-boundary inputs agree across both reference entry points.
- **`mainSort`'s equal-rotation placement is pattern-dependent** (T9). For
  `"abba"*2501` (nblock 10004) `origPtr` is 3407, not the class end 5001; for
  `"ab"*5001` it is the class end. Both libbzip2 sort paths therefore had to
  be ported exactly, including the shell-sorted `runningOrder`, the `SETMASK`
  bucket flags, the `copyStart`/`copyEnd` scan in step 2, the deterministic
  `fallbackQSort3` pseudo-random pivot (`r = (r*7621 + 1) % 32768`), and
  `fallbackSimpleSort`'s 4-gap pass. The last-column bytes are invariant under
  tie order (proved by the equal-rotation class argument), so only `origPtr`
  depends on the port's fidelity.
- **Packed vs slow per-group costs are byte-identical.** The reference's
  `nGroups == 6` fast path packs pairs of lengths into `u16` halves of a
  `u32` and adds 50 of them; the low half's maximum sum is `50 * 17 = 850`, so
  no carry reaches the high half, and the resulting `u16` costs equal the
  slow loop's sums. The port uses the slow loop (simpler, same bytes).
- **The workspace layout aliases phase-disjoint regions** as libbzip2 does:
  `ptr` is the sorted order through `generateMTFValues` and the block-output
  bit scratch during `sendMTFValues`; `work` holds the RLE1 block bytes, the
  sort `quadrant` (or `fallbackSort`'s `eclass`), and the MTF symbol list in
  turn. The bit writer's `bsBuff`/`bsLive` carry across block boundaries —
  a byte can be completed by bits from two blocks — so they live in `State`
  and only the per-block byte count resets. `encode.Buffer` sums to exactly
  7,518,052 bytes with the 4,096-byte `Writer` staging region and a 140-byte
  reserve; `@sizeOf` and each sub-region's worst-case capacity are pinned by
  comptime asserts and unit tests.
- **`maxCompressedLength`** is the note §5.1 provable bound:
  `S = n + n/4`; `blocks = 0` when `S == 0` else `S/99_981 + 1`;
  `bytes = (18 * (S + blocks) + 52_000 * blocks + 112 + 7) / 8`. The 18
  bits/symbol covers the 17-bit Huffman cap plus the 6-bits-per-50-symbol
  selector ceiling; 52,000 bits/block covers the block header, symbol map,
  tree descriptions, and slack; 112 bits is the stream header and footer
  (32 + 48 + 32) plus the 7-bit padding allowance. It returns 14 for empty
  input. It is loose by design and level-independent.
- **Stack policy (OQ5).** `encode.compress` carries the 7,518,052-byte
  `Buffer` on the stack (documented: threads need more than 8 MiB stack);
  `encode.compressBuffered`, `Writer.init`, and `Writer.streamAll` take a
  caller-placed `*encode.Buffer`. No allocator enters the codec.
- `BadBwt` is defensive: with `nblock <= 900_000` and every emitted symbol
  counted in `unzftab`, the reference's `unzftab`/`cftab`/`tPos` checks cannot
  fail from stream bytes; the walk's `tPos` bound holds for every index the
  link build produces. The error name stays in the vocabulary.
- An incremental CRC state cannot be shared with `std.hash.crc`: bzip2's
  parameterization is the MSB-first CRC-32/BZIP2 (`0x04C11DB7`, check
  `0xFC891918`), while `std.hash.crc.Crc32` is reflected ISO-HDLC. The kernel
  lives in `src/bzip2/crc32.zig`.
- The serving region is the `selectors` array: the pinned decoder `Buffer` has
  no separate output staging field, and `selectors` is free once a block's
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

`just test` runs the unit tests; `just bzip2-oracle` the encode and decode
conformance rows; `just fuzz 1M` the fuzz targets. Every decode test uses
`internal.sentinel` for the overrun check and cites the reference source or
Tsai section it validates; the encoder tests pin byte parity against libbzip2
1.0.8 streams at levels 1-9 (the existing Go/libbzip2 fixtures where they are
reference output, plus embedded pins and the live oracle). Fixture provenance
is recorded in `golden.zig`'s header and in `THIRD_PARTY.md`.
