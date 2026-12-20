# Brotli encoder levels research notes

Research for adding the remaining brotli encoder qualities (`q0`-`q11`
beyond the landed `q3`) to `src/brotli`. Every claim below is cited to the
vendored RFC (`docs/specs/rfc7932-brotli.txt`, cited as `§`) or to the
reference source at `path:line`; measurements are in §0.3 and name their
incantation. The existing registers are ground truth and not restated:
`brotli-notes.md` (decoder `BR` matrix, `T` rows), `brotli-encode-notes.md`
(the `q3` encoder's `EN` matrix and `EQ` register), and
`src/brotli/AGENTS.md` (the landed encoder's `E` findings).

## 0. Provenance and versions

### 0.1 What the flake actually pins

- `flake.nix:52-54` admits nixpkgs' `brotli` with the comment "admitted from
  1.2.0 up"; it does **not** pin a brotli version directly. `flake.lock`
  pins nixpkgs `nixos-unstable` rev `a349d4b3ce421fa2a68b233bf13609665ebf0884`,
  which currently builds **brotli 1.2.1**. The dev shell's `brotli` is
  1.2.1 (`/nix/store/fvgarsnxxl532xb0dci6zbxllvgmijls-brotli-1.2.1/bin/brotli`,
  `brotli --version` → `brotli 1.2.1`); the store also holds 1.2.0 binaries
  (`/nix/store/0ck2q3xzrl0f00ri3gfaqnxgq51pq72f-brotli-1.2.0/bin/brotli`).
  The oracle script (`scripts/brotli_oracle.py:225-235`) therefore asserts
  `>= 1.2.0` as a floor, not an exact pin.
- **The encoder source is identical between the two tags.** `diff -rq
  v1.2.0 v1.2.1` reports only `c/common/version.h`, `c/dec/decode.c`,
  `c/include/brotli/decode.h`, and `CHANGELOG.md`; `c/enc` and `c/tools` are
  byte-for-byte identical. The decoder change is the T9 fix recorded in
  `src/brotli/AGENTS.md`; nothing the encoder reads moved.
- Measured: the 1.2.0 and 1.2.1 CLIs emit **identical bytes** on 132 rows
  (11 shapes × `q0..q11`: eight 64-KiB corpus shapes, `prose-32768`, a
  1.1-MiB generated words shape, and a 1.02-MiB generated text shape), 0
  mismatches.
- The existing docs (`src/brotli/AGENTS.md`, `brotli-encode-notes.md`)
  name google/brotli **v1.2.0** as the source of record and say `brotli
  1.2.0` while flake.nix "pins" it; that is a provenance drift worth fixing
  in the same change as the levels work (§7, O8).
- Printed C source paths below are relative to
  `/tmp/brotli-levels-research/brotli-c` (the v1.2.1 tree fetched for this
  research; the v1.2.0 tree and the Go tree sit next to it; scratch deleted).

### 0.2 Fetched trees and licenses

| tree | tag | tarball sha256 | license | path |
|---|---|---|---|---|
| google/brotli | v1.2.1 | `98d35d11a78dc453aebb7d10c3748f3f73ff78c8267c0dc697b8631f67bf7e8f` | MIT (`LICENSE`: Copyright 2009-2016 the Brotli Authors) | `/tmp/brotli-levels-research/brotli-c` |
| google/brotli | v1.2.0 | `816c96e8e8f193b40151dad7e8ff37b1221d019dbcb9c35cd3fadbfe6477dfec` | MIT | `/tmp/brotli-levels-research/brotli-1.2.0` |
| andybalholm/brotli | v1.2.6 (the pin in `scripts/brotli_go/go.mod`) | `e32dbfdd58a8a6082c5159c00995cf837a9b65553efe47db72cdd008b65f5360` | MIT (`LICENSE`, same notice) | `/tmp/brotli-levels-research/brotli-1.2.6` |

Both are MIT; ports/transcribed constants go in `THIRD_PARTY.md` like the
existing brotli entries. Paths in this file cite `c/enc/...`, `c/tools/...`,
`c/common/...` in the v1.2.1 tree; Go paths are in the andybalholm tree.

### 0.3 Tools and measurements run

- `brotli 1.2.1` (flake), `brotli 1.2.0` (nix store), Go 1.27.4 with
  andybalholm v1.2.6 (a scratch driver wrapping `NewWriterLevel`, the same
  call as `scripts/brotli_go/main.go`). **No python `brotli` module** exists
  in this environment (`ModuleNotFoundError`); python is not an oracle.
- A scratch build of v1.2.1 with GCC 16.2.0 (`cmake -DCMAKE_BUILD_TYPE=Release`)
  was used for two verification rows:
  1. its output matched the flake's 1.2.1 CLI byte-for-byte on
     `text-32768`, `prose-65536`, the RFC text, and `big-words-1.1M` at
     `q0` and `q2..q11` (44/44 tested quality rows; q1 shares the fast path
     and is covered by the 1.2.0/1.2.1 comparison);
  2. instrumenting `ChooseHasher` (`quality.h:121-213`) printed the hasher
     actually selected on each branch (table in §1.3), and a copy with
     `BROTLI_MAX_SIMD_QUALITY` disabled (`platform.h:647-652`) produced
     identical bytes on the tested rows (`q5..q9` over 65 KiB, 390 KiB,
     1.1 MiB and 1.2 MiB inputs).
- Corpus shapes: `bench/corpus-gen/{prose,words,text,html,skewlit,mixed,random,rle}-{32768,65536}`
  (read-only), `docs/specs/rfc7932-brotli.txt` (389,979 bytes),
  `docs/slop/research/brotli-notes.md` (81,243 bytes), plus generated
  `big-words-1.1M` (1,100,000 bytes: random picks from 12 words),
  `big-text-1.02M` (1,080,000 bytes: one sentence repeated), and
  `mixed-1.2M` (1,200,000 bytes: RFC + notes + four corpus shapes repeated).
- Cross-version parity: 132/132 rows identical (§0.1).
- Sizes and reference timings (file form, auto window; one aarch64-linux
  box, best of 3, process included; reference's curve, **not** a performance
  claim about our code):

| q | prose64 ratio | words64 ratio | rfc7932 ratio | rfc MB/s | big-words1.1M ratio | big-words MB/s |
|---|---|---|---|---|---|---|
| 0 | 0.323 | 0.377 | 0.338 | 225.8 | 0.197 | 433.2 |
| 1 | 0.306 | 0.335 | 0.314 | 172.6 | 0.173 | 311.0 |
| 2 | 0.285 | 0.321 | 0.294 | 118.5 | 0.175 | 198.0 |
| 3 | 0.280 | 0.324 | 0.288 | 104.6 | 0.178 | 187.2 |
| 4 | 0.271 | 0.321 | 0.277 | 78.2 | 0.161 | 150.6 |
| 5 | 0.253 | 0.307 | 0.263 | 44.8 | 0.140 | 80.3 |
| 6 | 0.250 | 0.299 | 0.256 | 37.2 | 0.132 | 69.2 |
| 7 | 0.249 | 0.290 | 0.251 | 33.9 | 0.126 | 63.3 |
| 8 | 0.249 | 0.285 | 0.248 | 30.3 | 0.121 | 39.0 |
| 9 | 0.248 | 0.283 | 0.246 | 23.5 | 0.117 | 32.2 |
| 10 | 0.225 | 0.278 | 0.234 | 2.4 | 0.103 | 2.7 |
| 11 | 0.219 | 0.263 | 0.226 | 0.9 | 0.100 | 1.1 |

  (`text-65536` and `html-65536` are near-constant >0.999 ratios: 48-133
  bytes; `mixed`/`random` are incompressible and land at `N + 4..5` bytes
  (`ISUNCOMPRESSED`) at every quality; `rle-65536` is 13-80 bytes.)
- Header and first-meta-block measurements (`brotli -q N -c FILE`, auto
  window, parser for §9.1 WBITS and §9.2 MLEN):

| input | q | WBITS | first MLEN | output bytes |
|---|---|---|---|---|
| empty | 0,1 | 18 | empty last (`33`) | 1 |
| empty | 2..11 | 10 | empty last (`a1 01`) | 2 |
| 1 byte | 0,1 | 18 | uncompressed | 5 (`03 00 80 41 03`) |
| 1 byte | 2..11 | 10 | uncompressed | 6 (`21 00 00 04 41 03`) |
| 1008 B | 0,1 | 18 | 1008 | 67 / 20 |
| 1008 B | 2..11 | 10 | 1008 | 11-21 |
| 1009 B | 0,1 | 18 | 1009 | 67 / 20 |
| 1009 B | 2..11 | 11 | 1009 | 11-21 |
| prose-32768 | 2..11 | 16 | 32768 (last) | 7,824-10,220 |
| prose-65536 | 2..11 | 17 | 65536 (last) | 14,339-18,660 |
| rfc7932 (389,979) | 0 | 19 | 98,304 | 131,727 |
| rfc7932 | 1 | 19 | 131,072 | 122,356 |
| rfc7932 | 2,3 | 19 | 65,536 | 114,526 / 112,242 |
| rfc7932 | 4..11 | 19 | 389,979 (last, one meta-block) | 107,990..88,206 |
| big-text-1.02M | 0 | 21 | 524,288 | 495 |
| big-text-1.02M | 1 | 21 | 131,072 | 396 |
| big-text-1.02M | 2..11 | 21 | 1,080,000 (last) | 48-101 |

- Pipe form (`brotli -q N -c` on stdin): WBITS **24** at every quality,
  outputs identical to file form on prose-65536 except q3 (`18,351` vs
  `18,352`, the window differs: 24 vs 17).

## 1. The quality map

### 1.1 Which parameters select behavior (the C path)

The public path is `BrotliEncoderSetParameter` (`c/enc/encode.c:60-110`)
setting QUALITY / LGWIN / LGBLOCK / SIZE_HINT / MODE / NPOSTFIX / NDIRECT on
an uninitialized state, then `BrotliEncoderCompressStream`
(`encode.c:1609-1697`) or the one-shot `BrotliEncoderCompress`
(`encode.c:1271-1329`, which sets QUALITY, LGWIN, MODE, and SIZE_HINT =
`input_size` and runs one FINISH call). On the first call
`EnsureInitialized` (`encode.c:624-678`) does:

1. `SanitizeParams` (`quality.h:63-74`): clamp quality to 0..11, window to
   10..24 (30 with large-window; out of scope here).
2. `ComputeLgBlock` (`quality.h:76-94`): `q0/q1` → `lgblock = lgwin`;
   `q2/q3` → 14; `q4..q11` with `lgblock == 0` → 16, except `q >= 9` and
   `lgwin > 16` → `min(18, lgwin)`; an explicit LGBLOCK is clamped 16..24.
3. `ChooseDistanceParams` (`encode.c:598-622`): NPOSTFIX/NDIRECT = 0/0
   below q4 (and for all q4..q9 in practice; see §1.7).
4. `ComputeRbBits`/`RingBufferSetup` (`quality.h:96-106`,
   `ringbuffer.h:46-57`): the ring is `1 << (1 + max(lgwin, lgblock))` bytes
   plus a tail copy of `1 << lgblock`; `MaxMetablockSize = 1 << min(rb_bits, 24)`.
5. Stream header: `EncodeWindowBits(lgwin_effective)`; **`q0`/`q1` force the
   header window to `max(lgwin, 18)`** (`encode.c:650-656`), while
   `params.lgwin` itself stays as given (used for the fast block limit).
   The CLI writes WBITS 24 on a pipe (`tools/brotli.c:113`, `DEFAULT_LGWIN`)
   and picks the smallest `lgwin` in 10..24 whose `(1<<lgwin)-16` holds the
   file (`tools/brotli.c:1415-1427`); it sets SIZE_HINT = file length
   (`tools/brotli.c:1429-1433`). The auto-window thresholds `(1<<w)-16` are:
   1008 (w=10), 2032 (11), 4080 (12), 8176 (13), 16368 (14), 32752 (15),
   65520 (16), 131056 (17), 262128 (18), 524272 (19), 1048560 (20),
   2097136 (21), 4194288 (22), 8388592 (23), 16777200 (24, the cap for
   larger files). The library default quality is 11 and window 22
   (`c/include/brotli/encode.h:61-63`); the CLI default quality is 11
   (`tools/brotli.c:1467`).

`ChooseHasher` is called lazily at the first `HasherSetup`
(`hash.h:438-484`, from `InitOrStitchToPreviousBlock`, `hash.h:486-503`,
called by `EncodeData`), reading `params.size_hint`, `lgwin`, `quality`.
`UpdateSizeHint` (`encode.c:1594-1607`) fills SIZE_HINT on the first
`CompressStream` call if unset (the CLI sets it explicitly for files).

`WriteMetaBlockInternal` (`encode.c:484-596`) is the emission fork:

| quality | writer |
|---|---|
| 0, 1 | never reached on the normal path; `BrotliEncoderCompressStream` diverts to `BrotliEncoderCompressStreamFast` (`encode.c:1635-1639`, `1400-1522`) which calls `BrotliCompressFragmentFast` (`compress_fragment.c:747`) / `BrotliCompressFragmentTwoPass` (`compress_fragment_two_pass.c:612`) directly |
| 2 | `BrotliStoreMetaBlockFast` (`brotli_bit_stream.c:1212-1289`) |
| 3 | `BrotliStoreMetaBlockTrivial` (`brotli_bit_stream.c:1168-1210`) |
| 4-9 | `BrotliBuildMetaBlockGreedy` (`metablock.c:627-651`) + optional `BrotliOptimizeHistograms`, then `BrotliStoreMetaBlock` (`brotli_bit_stream.c:947-1086`) |
| 10, 11 | `BrotliBuildMetaBlock` (`metablock.c:126-287`) + `BrotliOptimizeHistograms`, then `BrotliStoreMetaBlock` |

All of `q2..q11` share the `ShouldCompress` entropy sampler
(`encode.c:443-469`), the uncompressed rollback (`bytes + 4 < output_bytes`,
`encode.c:586-595`), the `ISUNCOMPRESSED` writer (`brotli_bit_stream.c:1293-1324`),
and the meta-block assembly in `EncodeData` (`encode.c:962-1196`). `q0`/`q1`
have their own adaptation from snappy (`compress_fragment.c:7-13`), their
own literal/command prefix-code builders, their own uncompressed rewrite,
and no `ShouldCompress`/rollback shared with the others.

The meta-block merge rule in `EncodeData` (`encode.c:1118-1143`): below q4
it also flushes when `num_literals + num_commands >= 0x2FFF`
(`quality.h:31-35`); at q4+ that budget is gone and a meta-block only
flushes on `max_literals`/`max_commands` (`max_length/8`), `is_last`,
`force_flush`, or when the next input block would not fit. That is why
q2/q3 show a 65,536-byte first meta-block on text while q4+ show one
389,979-byte last meta-block on the RFC (§0.3).

### 1.2 The per-quality table

| q | class / writer | hasher (normal auto-window file) | block bits / depth | last-dist checks | lgblock | block splitter | context modeling | context mode | NPOSTFIX/NDIRECT | dictionary |
|---|---|---|---|---|---|---|---|---|---|---|
| 0 | one-pass fragment (`compress_fragment.c`) | fragment 5-byte hash, table bits in {9,11,13,15}, max 1<<15 | none | last distance only (+ `EmitCopyLenLastDistance`) | `lgwin` | none; blocks 98,304 then 65,536 merged ≤1 MiB | none | 13 zero bits (mode 0, NTREES 1) | 0/0 (compact 64-symbol distance tree) | none |
| 1 | two-pass fragment (`compress_fragment_two_pass.c`) | fragment 4/6-byte hash (`min_match` by table bits), max 1<<17 | none | same | `lgwin` | none; one 131,072-byte block per meta-block | none | 13 zero bits | 0/0 | none |
| 2 | fast static-entropy (`BrotliStoreMetaBlockFast`) | H2: quickly, bucket 16, sweep 1 slot, hash_len 5, USE_DICTIONARY 1 | 1 | 0 | 14 | none | none | 13 zero bits | 0/0 | fast Hash14 shallow (1 bucket) |
| 3 | trivial (`BrotliStoreMetaBlockTrivial`) | H3: quickly, bucket 16, sweep 2, hash_len 5, USE_DICTIONARY 0 | 2 | 0 | 14 | none | none | 13 zero bits | 0/0 | none (compiled out) |
| 4 | greedy + optimize (`BrotliBuildMetaBlockGreedy`) | H4: quickly, bucket 17, sweep 4, hash_len 5, dict 1; or H54 (bucket 20, sweep 4, hash_len 7, dict 0) when SIZE_HINT ≥ 1 MiB | 4 | 0 | 16 | greedy, no context splitter (`num_contexts = 1`) | none (q < 5 gate) | UTF8 (2) per literal type, trivial map | 0/0 | fast Hash14 shallow via H4; none via H54 |
| 5 | greedy + optimize | H40 (lgwin ≤ 16; 16 hops) / H58 (= H5 decisions, 4-byte hash + tag) / H68 | H58/H68: 16 bucket slots (q-1=4); H40: forgetful chain | 4 | 16 | greedy, context-aware splitter | static maps: 1/2/3 or complex 13 contexts (size hint ≥ 1 MiB) | UTF8 | 0/0 | fast Hash14 deep (2 buckets) |
| 6 | greedy + optimize | H40 (32 hops) / H58 / H68 | 32 bucket slots (q-1=5) | 4 | 16 | same | same | UTF8 | 0/0 | fast Hash14 deep |
| 7 | greedy + optimize | H41 (lgwin ≤ 16; 56 hops) / H5 / H6 | 64 bucket slots (bucket 15) | 10 | 16 | same | same, 3-context candidate enabled (HQ context gate ≥ 7) | UTF8 | 0/0 | fast Hash14 deep |
| 8 | greedy + optimize | H41 (112 hops) / H5 / H6 | 128 bucket slots (bucket 15) | 10 | 16 | same | same | UTF8 | 0/0 | fast Hash14 deep |
| 9 | greedy + optimize | H42 (lgwin ≤ 16; banks; 224 hops) / H5 / H6 | 256 bucket slots (bucket 15) | 16 | 16, or min(18, lgwin) when lgwin > 16 (18 for auto files > 131,056) | same | same; sparse spree 512 | UTF8 | 0/0 | fast Hash14 deep |
| 10 | HQ split + zopfli (`BrotliBuildMetaBlock`, H10) | H10: 4-byte hash, bucket 17, binary tree, comp length 128, search depth 64 | tree depth 64 | zopfli: last 16 distance-code candidates | 16 or min(18, lgwin) when lgwin > 16 | `BrotliSplitBlock` (block_splitter.c), 3 iterations, + clustering | clustered 64-context literal histograms, ≤256 trees; clustered distance maps | UTF8 or SIGNED (3) if not mostly UTF8 (`kMinUTF8Ratio` 0.75) | searched: npostfix 0..3, ndirect = msb << npostfix (msb 0..15) | full LUT, all transforms |
| 11 | HQ split + HQ zopfli | H10 | tree depth 64 | zopfli: 5 start candidates; last 16 | 16 or min(18, lgwin) | `BrotliSplitBlock` 10 iterations + clustering | same | UTF8 or SIGNED | searched, same | full LUT |

Footnotes and citations:
- Gates: `quality.h:17-29` (`MAX_QUALITY_FOR_STATIC_ENTROPY_CODES 2`,
  `MIN_QUALITY_FOR_BLOCK_SPLIT 4`, `MIN_QUALITY_FOR_NONZERO_DISTANCE_PARAMS 4`,
  `MIN_QUALITY_FOR_OPTIMIZE_HISTOGRAMS 4`,
  `MIN_QUALITY_FOR_EXTENSIVE_REFERENCE_SEARCH 5`,
  `MIN_QUALITY_FOR_CONTEXT_MODELING 5`,
  `MIN_QUALITY_FOR_HQ_CONTEXT_MODELING 7`,
  `MIN_QUALITY_FOR_HQ_BLOCK_SPLITTING 10`, `ZOPFLIFICATION_QUALITY 10`,
  `HQ_ZOPFLIFICATION_QUALITY 11`); `BROTLI_MAX_QUALITY 11`,
  `BROTLI_DEFAULT_QUALITY 11` (`c/include/brotli/encode.h:40-63`).
- `q4..q9` never take the HQ distance-parameter search, so NPOSTFIX/NDIRECT
  are 0/0 there even though the constant gate is 4
  (`encode.c:569-583`, `metablock.c:126-189` is only the q10/11 caller).
- `q2` command/distance tree: `BrotliStoreMetaBlockFast` uses precomputed
  static trees when `n_commands <= 128` (59-bit command tree from
  `StoreStaticCommandHuffmanTree`, 28-bit distance tree from
  `StoreStaticDistanceHuffmanTree`, depths 448×9 + 256×11 and 64×6;
  `entropy_encode_static.h:25-78, 524-541`, `brotli_bit_stream.c:1227-1254`),
  and fresh trees otherwise (`brotli_bit_stream.c:1255-1282`).
- `q3` trivial is the existing implementation: 13 zero bits, three fresh
  trees (`encode.zig` `storeTrivial`).
- `q4..q9` context mode is UTF8 (2), written 2 bits per literal block type
  (`brotli_bit_stream.c:994-996`); q0-q3 write 13 zero bits so mode 0
  (LSB6) with NTREESL/NTREESD 1.
- `q4..q9` `ChooseContextMode` only checks `quality >= 10`
  (`encode.c:472-482`), so they never choose SIGNED.

### 1.3 The hashers (and a build-flag caveat)

`ChooseHasher` (`quality.h:121-213`) in full, with the measured selected
type on this aarch64/GCC CLI (the instrumented build; `-w` absent = auto
window; `hint` = file length from CLI SIZE_HINT):

| q | W ≤ 16 | W > 16, hint < 1 MiB | hint ≥ 1 MiB and W ≥ 19 |
|---|---|---|---|
| 2 | H2 | H2 | H2 |
| 3 | H3 | H3 | H3 |
| 4 | H4, or H54 if hint ≥ 1 MiB (q4 does not require W ≥ 19) | H4 | H54 |
| 5 | H40 | H58 | H68 |
| 6 | H40 | H58 | H68 |
| 7 | H41 | H5 | H6 |
| 8 | H41 | H5 | H6 |
| 9 | H42 | H5 | H6 |
| 10, 11 | H10 | H10 | H10 |

Measured selections (instrumented v1.2.1, `ChooseHasher` print):
`text-32768` (W16): q5/6 `type=40`, q7/8 `41`, q9 `42`;
`prose-65536` (W17): q5 `58 b=14 block=4 last=4`, q6 `58 b=14 block=5
last=4`, q7 `5 b=15 block=6 last=10`, q8 `5 b=15 block=7 last=10`, q9 `5
b=15 block=8 last=16`; `rfc7932` (W19, hint 389,979): same as prose64;
`big-words-1.1M` (W21, hint 1,100,000): q4 `54`, q5/6 `68 b=15 block=4/5
last=4`, q7 `6 b=15 block=6 last=10`, q8 `6 b=15 block=7 last=10`, q9 `6
b=15 block=8 last=16`. q0/q1 do not call `ChooseHasher` (fast path).

Hasher implementations:
- **H2** (`hash_longest_match_quickly_inc.h` via `hash.h:243-251`):
  `BUCKET_BITS 16`, `BUCKET_SWEEP_BITS 0` (1 candidate), `HASH_LEN 5`,
  `USE_DICTIONARY 1`. Hash = top 16 bits of `(load64le << 24) * kHashMul64`
  (`hash_longest_match_quickly_inc.h:25-31`; `kHashMul64` =
  `0x1FE35A7BD3579BD3`, `hash_base.h:21-22`). `FindLongestMatch`
  (`:147-263`): last-distance candidate first (len ≥ 4); if that wins it
  stores the bucket and **returns without checking the bucket candidate**
  (`:182-184`); else the single bucket slot is checked.
- **H3** (`hash.h:253-260`): inherits `BUCKET_BITS 16` and `HASH_LEN 5`
  from H2, `BUCKET_SWEEP_BITS 1` (2 slots spaced 8), `USE_DICTIONARY 0`.
  This is the landed `encode_match.zig` hasher (the quality.h comment's
  "b17" is the known stale comment, E4).
- **H4** (`hash.h:262-271`): `BUCKET_BITS 17`, `BUCKET_SWEEP_BITS 2`
  (4 slots), `HASH_LEN 5`, `USE_DICTIONARY 1`; table is a single
  `1 << 17` u32 array (sweep slots are offsets into the same masked table,
  `buckets_[(key + off) & mask]`, `:95-106`).
- **H54** (`hash.h:321-331`): `BUCKET_BITS 20`, `BUCKET_SWEEP_BITS 2`,
  `HASH_LEN 7`, `USE_DICTIONARY 0`; `1 << 20` u32 table (4 MiB).
- **H5** (`hash_longest_match_inc.h`): 4-byte hash
  `(load32le * kHashMul32) >> shift` (`:23-29`); bucket bits 14 or 15;
  `block_bits = quality - 1`; per-bucket ring of that many past positions
  (`:74-89, 104-114`); `FindLongestMatch` (`:156-275`) tries
  `num_last_distances_to_check` cache entries (4/10/16, with
  `PrepareDistanceCache` ±1..3 offsets, `hash.h:72-91`), accepts len ≥ 3
  or (len == 2 && i < 2), applies `BackwardReferencePenaltyUsingLastDistance`
  for i > 0 (`hash.h:127-130`), then walks the bucket newest → oldest with
  4-byte compare and `FindMatchLengthWithLimit`; pushes the position;
  dictionary search (`shallow=false`, 2 buckets) only if the score did not
  move (`:270-274`).
- **H6** (`hash_longest_match64_inc.h`): 8-byte hash using
  `hash_mul_ = kHashMul64 << (64 - 40)` and top 15 bits
  (`:23-32, 63`); bucket bits asserted 15; same ring/scan as H5 but can
  find 2-byte last-distance matches and requires 4-byte prefix (`first4`)
  (`:183-267`). The 8-byte hash means a true 4-byte match with differing
  bytes 4..7 can hash differently (relevant to H68 below).
- **H40/H41/H42** (`hash_forgetful_chain_inc.h`): 4-byte hash, bucket 15,
  forgetful chain over banks: H40 one 64-KiB-slot bank, `num_last = 4`,
  max_hops 16 (q5) / 32 (q6); H41 one bank, `num_last = 10`, max_hops 56
  (q7) / 112 (q8); H42 512 banks × 512 slots, `num_last = 16`, max_hops
  224 (q9). `max_hops = (quality > 6 ? 7 : 8) << (quality - 4)`
  (`:83-91`); `tiny_hash` filters last-distance candidates (`:218-246`);
  `Store` prepends a node with 16-bit delta (`:133-149`).
- **H58/H68** (`hash_longest_match_simd_inc.h` /
  `hash_longest_match64_simd_inc.h`): the SIMD-tag variants of H5/H6.
  `platform.h:647-652` defines `BROTLI_MAX_SIMD_QUALITY 7` for MSVC x64
  (`_M_X64`) and 6 for any other compiler with `__builtin_ctzll`
  (`BROTLI_TZCNT64`, line 527-543) — i.e. GCC/Clang on the fleet's x86_64
  and aarch64 both get **6**, so q5/q6 select H58/H68 and q7+ select H5/H6.
  H58's tag is 8 extra bits of the same 4-byte hash (key = top
  `bucket_bits`, tag = next 8 bits); because equal 4 bytes imply equal hash,
  its candidate filtering is lossless and it matches H5's decisions (save
  uint16 wrap after 65,536 stores in one bucket). H68 uses the same 8-byte
  hash as H6, key = top 15 bits, tag = bits 41..48 (`:26-32, 68`), and scans
  only entries whose tag matches (`:246-296`): a 4-byte match whose bytes
  4..7 differ has a different hash and can be filtered, so H68 is not
  provably identical to H6 in the collision corner. Measured: a build with
  SIMD disabled vs enabled produced identical bytes on all tested rows
  (q5..q9, 65 KiB/390 KiB/1.1 MiB/1.2 MiB), so the corner did not fire on
  this corpus; the port must still implement H68's tag filter (or prove the
  oracle never sees it) to match the flake CLI's GCC build.
- **H10** (`hash_to_binary_tree_inc.h`, `hash.h:227-237`): 4-byte hash
  `(load32le * kHashMul32) >> (32-17)`; each bucket is a binary search tree
  of 128-byte sequences keyed lexicographically, re-rooted per position,
  max search depth 64 (`:114-193`); `FindAllMatches` (`:202-266`) first
  scans up to 16 (q10) or 64 (q11) bytes back for 2-byte matches, then the
  tree, then the full static dictionary (`BrotliFindAllStaticDictionaryMatches`);
  forest indexing uses `pos & ((1<<lgwin)-1)` (`:34-65`). Its `StitchToPreviousBlock`
  stores 127 prior positions (`:298-326`), not 3.

Go v1.2.6 reference (`NewWriterLevel`, the c2go port) maps qualities 0..11
through the same quality constants (`quality.go:133-195`) but differs in
two hash details, which explains the measured parity pattern:
- Go's quickly hashers use `kHashMul64 = 0x1E35A7BD1E35A7BD`
  (`hash_longest_match_quickly.go:26-32`, `hash.go:53`), while C uses
  `0x1FE35A7BD3579BD3` (`hash_base.h:21-22`) — q2..q4 diverge.
- Go's `h6` masks the 5-byte prefix into the low 40 bits and multiplies,
  then shifts right by `64 - bucket_bits` (`h6.go:26-31, 46-47`), while C
  H6 left-shifts the multiplier by 24 and takes the top 15 bits
  (`hash_longest_match64_inc.h:25-28, 63`); different bit ranges of the
  product — q5..q9 diverge once the `size_hint >= 1 MiB && lgwin >= 19`
  branch selects H6/H68. On inputs below that branch (the 4-byte-hash
  hashers) Go matched C on every tested W22 row (q5..q11, sizes ≤390 KiB).
- q10/q11 (H10 + zopfli + HQ split) matched C byte-for-byte on all tested
  rows including `mixed-1.2M` (134,481 / 129,939 bytes), so Go is a
  readable second reference for the optimal-parse tiers.
Go's `NewWriterV2` is a separate experimental matchfinder-based encoder
(levels 0..9, clamped to 9; level 0/1 ZFast + `FastEncoder`, 2 ZDFast, 3 ZM,
4 Trio, 5/6 Bargain1, 7 Bargain2 Skip, 8 Bargain2, 9 Bargain3, 64 KiB
blocks, `Encoder` writing trivial 13-bit headers; `writer.go:123-161`,
`encoder.go`, `encoder_fast.go`) — not the C quality semantics and not an
oracle for parity.

### 1.4 Block splitting, clustering, and histogram optimization

- **Greedy splitter (q4..q9)** — `BrotliBuildMetaBlockGreedy`
  (`metablock.c:627-651`, `548-625`): streaming splitter per category
  (`metablock_inc.h:14-183`) with
  literal min_block 512 / threshold 400.0, command 1024 / 500.0, distance
  512 / 100.0 (`metablock.c:560-577`); decisions compare
  `BrotliBitsEntropy` sums (double) and merge with the last/second-last
  type; the literal path uses `ContextBlockSplitter` (same idea, one
  histogram per static context, `metablock.c:303-515`) when
  `num_contexts > 1`. Only the HQ `BrotliSplitBlock` copies literals out
  into an array first (`block_splitter.c:39-73`); the greedy path walks
  the commands directly.
- **HQ splitter (q10/q11)** — `BrotliSplitBlock` (`block_splitter.c:123-196`)
  runs `SplitByteVector` over the concatenated literals, the 704 command
  codes, and the distance prefixes (only commands with copy length and
  `cmd_prefix >= 128`). Constants: `kMaxLiteralHistograms 100`,
  `kMaxCommandHistograms 50`, switch costs 28.1 / 13.5 / 14.6, strides
  70 / 40 / 40, symbols per histogram 544 / 530 / 544,
  `kMinLengthForBlockSplitting 128` (`:24-37`). `FindBlocks` is a
  Viterbi-like path with a 2000-symbol discounted prologue
  (`block_splitter_inc.h:66-166`), refined `iters = quality < 11 ? 3 : 10`
  times (`:458`), then `ClusterBlocks` pre-clusters batches of 64 and
  clusters to ≤256 types (`:203-395`; `HISTOGRAMS_PER_BATCH 64`,
  `CLUSTERS_PER_BATCH 16`, `block_splitter.c:85-86`), using the pair-queue
  cluster in `cluster_inc.h:14-155` and `BrotliPopulationCost`
  (`bit_cost_inc.h:12-125`, double math over `FastLog2`).
- **Clustering** (`cluster.c`, `cluster_inc.h`): pair cost
  `0.5 * ClusterCostDiff(sizes) - bit_cost(a) - bit_cost(b)`; queue order
  `HistogramPairIsLess` compares `cost_diff` then `(idx2 - idx1)`; greedy
  merge until no negative-diff pair or the max-cluster cap; then remap and
  canonical reindex (`BrotliHistogramRemap`, `BrotliHistogramReindex`,
  `:174-249`, `:251-323`). `BrotliClusterHistograms` caps input batches at
  64 and pair counts at `min(64*clusters, (clusters/2)*clusters)`.
  The HQ path uses this for literal histograms (`num_types * 64` inputs,
  max 256 out) and distance histograms (`num_types * 4` inputs, max 256);
  command histograms are one per command block type (`metablock.c:229-286`).
- **Histogram optimization (q4+)** — `BrotliOptimizeHistograms` calls
  `BrotliOptimizeHuffmanCountsForRle` on every literal, command, and
  distance histogram (`metablock.c:653-671`, `entropy_encode.c:241-360`),
  smoothing counts before tree construction. It mutates counts only; the
  emitted symbols still use the final depths/bits. Part of the q4 parity
  surface even where no block splitting triggers.

### 1.5 Context modeling and context maps

- **q4**: `DecideOverLiteralContextModeling` returns immediately
  (`encode.c:407-441`, gate q < 5), so `num_contexts = 1`; the literal
  splitter is the plain one; `literal_context_map_size` stays 0 and
  `BrotliStoreMetaBlock` writes the **trivial literal context map** for the
  literal block types (`StoreTrivialContextMap`, 64 contexts per type all
  mapping to that type's tree, `brotli_bit_stream.c:794-830, 998-1001`).
  Distance context maps are also trivial (4 contexts per distance type).
- **q5..q9 static modeling**: `DecideOverLiteralContextModeling`
  (`encode.c:410-441`) energy-samples UTF-8 byte-prefix bigrams over
  64-byte strides every 4,096 bytes. `ChooseContextMap`
  (`encode.c:264-323`) picks 1 context (saving < 0.2 bits), 2 contexts
  (`kStaticContextMapSimpleUTF8`), or 3 contexts
  (`kStaticContextMapContinuation`); for quality < 7 the 3-context option
  is suppressed (`entropy[3] = entropy[1] * 10`). `ShouldUseComplexStaticContextMap`
  (`encode.c:328-408`) tries the 13-context `kStaticContextMapComplexUTF8`
  only when `size_hint >= 1 MiB` and the entropy tests pass. The chosen
  map is replicated per literal block type by `MapStaticContexts`
  (`metablock.c:517-537`) into `literal_context_map_size =
  num_types << 6`; `BrotliStoreMetaBlock` then writes it with
  `EncodeContextMap`.
- **q10/q11 clustered modeling**: `BrotliBuildMetaBlock`
  (`metablock.c:198-286`) builds `num_literal_types * 64` context
  histograms through `BrotliBuildHistogramsWithContext`
  (`histogram.c:44-97`), clusters them to ≤256 trees with
  `BrotliClusterHistogramsLiteral`, and does the same for the
  `num_distance_types * 4` distance context histograms; the mode is
  UTF8 or SIGNED (`encode.c:472-482`, `utf8_util.c:17-81`). When
  `disable_literal_context_modeling` is set the map is replicated across
  the 64 contexts (`metablock.c:254-264`).
- **Context map wire writer** (`EncodeContextMap`,
  `brotli_bit_stream.c:683-734`): `StoreVarLenUint8(num_clusters - 1)`;
  if > 1, MoveToFront the map, run-length-code zero runs with
  `max_run_length_prefix` ≤ 6 (`MoveToFrontTransform 592-618`,
  `RunLengthCodeZeros 626-673`), write `use_rle` + 4-bit
  `max_run_length_prefix - 1`, a Huffman tree over
  `num_clusters + max_run_length_prefix` symbols, the RLE symbols + extra
  bits, and IMTF = 1. The trivial map writer (`StoreTrivialContextMap`)
  writes a fixed RLEMAX = `context_bits - 1`, a minimal tree, and IMTF 1
  when `num_types > 1`.
- **Context IDs** are RFC §7.1's `Lut0[p1] | Lut1[p2]` (UTF8), or
  `Lut2[p1] << 3 | Lut2[p2]` (SIGNED), etc.; the decoder's `command.zig`
  already carries the Luts (`command.zig:155-225, 1158`). Distance context
  is `CommandDistanceContext` (`command.h:166-173`, RFC §7.2): `c` in
  0..2 for command codes whose `r = cmd_prefix >> 6` is in {0,2,4,7} and
  `c = cmd_prefix & 7 <= 2`, else 3.

### 1.6 Prefix-code construction and emission

Two builders exist; a port needs both:

- **General builder** (`BuildAndStoreHuffmanTree`,
  `brotli_bit_stream.c:349-397`): `BrotliCreateHuffmanTree`
  (`entropy_encode.c:68-145`) with depth limit 15, tie-break by symbol
  index descending (`:44-51`), count-limit retry, then simple form (≤4
  symbols: §3.4, tree-select at 4) or `BrotliStoreHuffmanTree`
  (`brotli_bit_stream.c:283-345`), which RLE-serializes the depth sequence
  with `DecideOverRleUse` (`entropy_encode.c:372-400`) and builds the
  code-length code with depth limit 5, HSKIP and the fixed 18-symbol
  order. This is the existing `encode_huffman.zig` / `encode.zig` path.
- **Fast builder** (`BrotliBuildAndStoreHuffmanTreeFast`,
  `brotli_bit_stream.c:404-573`): used for **q0/q1 literal trees and all
  q2 fresh trees** (q2 static path is the exception). It differs from the
  general builder: sort comparator is `total_count <` only (no symbol
  tie-break, `:399-402`); `BrotliSetDepth` limit is **14**
  (`:494`); the complex form always emits the fixed 40-bit code-length
  code (`StoreStaticCodeLengthCode`, `entropy_encode_static.h:86-90`) and
  uses the precomputed RLE tables `kCodeLengthDepth/Bits`,
  `kZeroRepsDepth/Bits`, `kNonZeroRepsDepth/Bits`
  (`entropy_encode_static.h:20-22, 92-522`). Its simple form reuses
  §3.4's rules with `max_bits` widths. A Zig port must copy this builder,
  its sort, and its tables verbatim or byte parity will drift.
- **Static q2 trees**: 704-symbol command depths (448×9 + 256×11) and
  64-symbol distance depths (6 bits each), emitted by the two hardcoded
  bit patterns `0x92624416307003` (56 bits) + 3 zero bits, and
  `0x0369DC03` (28 bits) (`entropy_encode_static.h:25-78, 524-541`).
- **Emission order** (`BrotliStoreMetaBlock` data loop,
  `brotli_bit_stream.c:1034-1078`): per command, command symbol, command
  extra bits (`StoreCommandExtra`), literals in order (context-selected
  when a map exists), copy position advance, distance symbol + extra bits
  when copy length != 0 and `cmd_prefix >= 128`; matches RFC §10's decode
  order. `StoreBlockSwitch` (type via
  `InitBlockTypeCodeCalculator` {last=1, second=0} + `NextBlockTypeCode`:
  symbol 1 for last+1, 0 for second-last, else type+2; then block-length
  prefix code over 26 symbols; first block's type is not coded) is written
  in the header for block 0 and inline before a symbol when the current
  block length hits 0 (`brotli_bit_stream.c:34-65, 737-791, 879-918`).

### 1.7 Distance encoding

- q0/q1 use a compact 64-command + 64-distance alphabet, remapped into
  the RFC 704-symbol command table and the 64-symbol distance table by
  fixed depth-remap arrays (`compress_fragment.c:117-167`,
  `compress_fragment_two_pass.c:58-105`; compact layout documented at
  `compress_fragment.h:29-37`). Distance symbol 0 is the last-distance
  code; `EmitDistance` maps a distance to symbols 16..63 (`d+3`, log2
  bits, prefix), matching §4 at NPOSTFIX=0/NDIRECT=0.
- q2..q9 always write NPOSTFIX=0, NDIRECT=0 (64-symbol distance
  alphabet); `PrefixEncodeCopyDistance` (`prefix.h:23-46`), the §4 short
  ring (`ComputeDistanceCode`, `backward_references.c:25-47`), and the
  four-entry cache {4, 11, 15, 16} (E1) are the existing q3 math
  unchanged.
- q10/q11: `BrotliBuildMetaBlock` searches (npostfix 0..3, ndirect =
  `msb << npostfix` with msb 0..15, min cost over distance-histogram
  population cost + extra bits, `metablock.c:156-189`), then recomputes
  every command's `dist_prefix_`/`dist_extra_` with
  `RecomputeDistancePrefixes` (`:58-80`). Current q3 helpers hardcode
  NPOSTFIX=0/NDIRECT=0 and must be generalized (`prefixEncodeCopyDistance`,
  `restoreDistanceCode`, distance histogram length up to
  `alphabet_size_limit`, command `dist_prefix` 10-bit symbol field limits
  for the alphabet sizes; maximum 544 effective symbols for the 32-bit
  encoder, `backward_references_hq.c:30-31`).

### 1.8 Static dictionary use

- **q2, q4, q5..q9 (fast path)**: `SearchInStaticDictionary`
  (`hash.h:171-194`) called from the hasher when no window match beat the
  score (`hash_longest_match_quickly_inc.h:255-259` for H2/H4;
  `hash_longest_match_inc.h:270-274`, `hash_longest_match64_inc.h:272-276`,
  `hash_forgetful_chain_inc.h:294-298` for the chain hashers). Throttled by
  `dict_num_matches < (dict_num_lookups >> 7)`; key = `Hash14(data) << 1`
  (`hash.h:24-29`), one bucket for shallow (quickly: H2/H4) or two for deep
  (chain). `TestStaticDictionaryItem` (`hash.h:132-169`) matches the raw
  word and applies only the 10 cutoff transforms (`cutoffTransformsCount
  10`, `kCutoffTransforms` `0x071B520A_DA2D3200`, decoding formula with
  `(cut << 2) + ((cutoffTransforms >> (cut * 6)) & 0x3F)`); distance =
  `max_backward + 1 + word_idx + (transform_id << size_bits_by_length[len])`,
  `len_code_delta = len - matchlen`. Table shape:
  `kStaticDictionaryHashWords[32768]` (`u16` word index) and
  `kStaticDictionaryHashLengths[32768]` (`u8` length), bucket =
  `(Hash14 << 1) + (len < 8)`, shorter length / smaller index preferred on
  collision (`encoder_dict.c:367-393`, `dictionary_hash.h:19-24`,
  `dictionary_hash_inc.h`). H3 and H54 have `USE_DICTIONARY 0`; q4 with
  `size_hint >= 1 MiB` uses H54 and therefore does no dictionary search.
- **q10/q11 (full LUT)**: H10's `FindAllMatches` calls
  `BrotliFindAllStaticDictionaryMatches` (`hash_to_binary_tree_inc.h:244-264`,
  `static_dict.c:497-520`) with a 32,768-bucket, 31,705-entry `DictWord`
  table (`static_dict_lut.h:27-35`; generated by
  `static_dict_lut.c:25-192`: identity + `UPPERCASE_FIRST` (10) +
  `UPPERCASE_ALL` (44) entries, deduped), and `static_dict.c:72-493`
  walks every word transform's branches (identity, omit-last 1..9 with
  `ing ` / ` ` suffixes, omit-first, uppercase forms, prefixes/suffixes,
  `.com/`, ` the `, etc.). `AddMatch` packs `(distance << 5) + len_code`;
  the match consumer converts `dict_id >> 5` and `dict_id & 31` into
  `InitDictionaryBackwardMatch(distance = dictionary_distance + (dict_id >> 5) + 1, len, len_code)`
  (`hash_to_binary_tree_inc.h:248-262`).
- Both paths carry the produced/copy length distinction already present in
  the existing `Command` (`copy_len` vs `copy_len_code`), but
  `encode_match.initCommand` only sets them equal today; dictionary
  commands need `copy_len = matchlen`, `copy_len_code = len`, and the
  length code built from `copy_len_code` (§2.3 of `brotli-encode-notes.md`,
  `command.h:119-135`). MLEN/produced-length rules are §8/§9.3 and were
  already pinned by the decoder's `dictionary_mlen_overrun` fixture.

### 1.9 q10/q11 optimal parsing (zopfli) and HQ split

- **q10** `BrotliCreateZopfliBackwardReferences` -> `BrotliZopfliComputeShortestPath`
  (`backward_references_hq.c:707-795`): at each position `i` (while
  `i + 3 < num_bytes`) H10's `FindAllMatches` returns the candidate
  window matches plus all dictionary matches; long best matches
  (`> 150`) collapse to the longest match; `UpdateNodes` (`:414-585`)
  does the DP:
  - 8-entry `StartPosQueue` sorted by `costdiff` (`:278-310`);
  - minimum copy length pruning (`ComputeMinimumCopyLength`, `:314-337`);
  - up to `MaxZopfliCandidates` (1 for q10, 5 for q11) start positions;
  - last 16 quasi-distances (`kDistanceCacheIndex`/`Offset`,
    `:35-40`) tried first, then all window/dictionary matches for `k < 2`
    start candidates, trying every length up to the match length (except
    long/dictionary matches where only the maximum length is tried);
  - costs from a float `ZopfliCostModel` (`:85-255`): initial model from
    `BrotliEstimateBitCostsForLiterals` (`literal_cost.c:129-174`,
    UTF-8-aware window 495 vs 2000, `FastLog2`), `cost_cmd[i] =
    FastLog2(11+i)`, `cost_dist[i] = FastLog2(20+i)`;
  - long-copy skip: `BROTLI_LONG_COPY_QUICK_STEP 16384`; if a single
    match exceeds 150, skipped positions are evaluated with
    `EvaluateNode` only and their hashes stored (`:772-789`; `StoreRangeH10`
    optimizes long ranges, `hash_to_binary_tree_inc.h:280-296`);
  - shortest path reconstructed through `u.next` (`:587-601`), commands
    emitted by `BrotliZopfliCreateCommands` (`:604-647`) with deltas,
    distance ring pushes only for non-dictionary codes, and
    `InitCommand`.
- **q11** `BrotliCreateHqZopfliBackwardReferences` (`:814-935`): first
  collects every position's matches into a growable `BackwardMatch` array
  (`matches_size = 4 * num_bytes`, `num_matches[u32]` per position),
  skipping long matches (`> 325`) by keeping only the longest and zeroing
  skipped positions; then runs `ZopfliIterate` (`:649-687`) twice: pass 0
  with the literal-cost model, pass 1 with `ZopfliCostModelSetFromCommands`
  built from pass 0's commands (`:149-207`, Shannon costs with 1-bit floor,
  missing-symbol cost `log2(sum + missing) + 2`, cumulative literal carry).
  `MaxZopfliLen` 325, `MaxZopfliCandidates` 5
  (`quality.h:41-49`); `short_match_max_backward` 64 vs 16
  (`hash_to_binary_tree_inc.h:213-214`).
- **HQ split for both**: `BrotliBuildMetaBlock` (see §1.4/§1.5), plus
  `ChooseContextMode` UTF8/SIGNED, the NPOSTFIX/NDIRECT search
  (§1.7), and `BrotliOptimizeHistograms`.
- **Memory (important for API)**: `ZopfliNode` is 16 bytes
  (`length`, `distance`, `dcode_insert_length`, union cost/shortcut/next,
  `backward_references_hq.c:260-269`); q11 also holds
  `4 * num_bytes * 8`-byte `BackwardMatch` arrays plus `num_matches`
  (`:821-833`), so a single 1 MiB meta-block costs tens of MiB and the
  worst case at max window (16 MiB meta-block) is hundreds of MiB. See
  §2.4.

### 1.10 Piecewise vs main-loop behavior summary

- q0: `BrotliEncoderCompressStreamFast` per input call (`block_size =
  min(1<<lgwin, available_in)`, `is_last` only on `FINISH` with
  `available_in == block_size`); `BrotliCompressFragmentFast`
  (`compress_fragment.c:419-733`): 5-byte hash (32-bit multiplier,
  table bits in {9,11,13,15}), skip heuristic (`skip++ >> 5`), first block
  98,304 bytes then 65,536-byte blocks merged into the meta-block when
  `total + block <= 1 MiB` and `ShouldMergeBlock` (`:365-382`, sample rate
  43) passes; literal histogram from raw input (sample rate 29 for
  ≥32 KiB, first-11 weight tweak, fast builder max_bits 8); initial
  command/distance codes hardcoded (`InitCommandPrefixCodes`,
  `encode.c:202-242`, 448-bit pattern) then rebuilt per block from
  `kCmdHistoSeed`-seeded histograms; uncompressed rewrite inside a
  meta-block (`ShouldUseUncompressedMode`, `:387-396`) and full rewrite
  if output > 31 + input*8 bits (`:774-777`); trailing ISLAST+ISLASTEMPTY
  appended when `is_last` (`:779-783`); empty input writes `33`
  (header 18 + last+empty) through the same path.
- q1: `BrotliCompressFragmentTwoPass` (`compress_fragment_two_pass.c:612-641`):
  table bits 8..17; `min_match = table_bits <= 15 ? 4 : 6` (`:605`);
  each 128-KiB block independently finds commands into scratch buffers,
  `ShouldCompress` checks `num_literals < 0.98 * block` else the 43-sample
  entropy test (`:526-541`), emits a compressed block (literal tree fast
  builder; fresh 64+64 command/distance trees from the block's histogram
  plus one seed count at codes 1, 2, 64, 84, remapped differently from q0)
  or an uncompressed block; final whole-call rewrite if output > 31 +
  input*8 bits; `is_last` only appends the two ISLAST bits.
- q2/q3/q4..q11 main loop: `EncodeData` driven by InputBlockSize
  (`1 << lgblock`); matcher + command buffer; merge/flush per §1.1;
  `WriteMetaBlockInternal` per class; q4+ additionally
  `BrotliOptimizeHistograms`; q10/11 also the HQ split and zopfli
  matcher. `BrotliEncoderCompress` (library one-shot) on empty input
  returns the 1-byte `06` shortcut (`encode.c:1244-1246, 1285-1290`); the
  CLI never hits it (§0.3).

## 2. What the q3 encoder has, and what each rung needs

### 2.1 Existing inventory (paths in `src/brotli/`)

- `encode.zig`: `BitWriter`/`Sink` (slice, stream, count) with the
  two-pass size-then-write pattern (`:200-278`, `:493-570`), `State`
  (`:344-...`), `windowBitsFor` (`:124-130`), `maxMetablockSize` (`:132-137`,
  currently `1 << min(1+max(lgwin,14), 24)`), `max_num_delayed_symbols`
  flush (`:31, 430-436`), `shouldCompress` + `fastLog2` table
  (`:618-641`, table at `:1020+`), `buildHistograms`/`storeTrivial`/
  `storeData` (`:642-746`), `storeUncompressed`/`encodeMlen`
  (`:748-790`), tree emission
  `storeSimpleHuffmanTree`/`storeCodeLengthCode`/`storeTreeToBitMask`/
  `storeHuffmanTree`/`buildAndStoreHuffmanTree` (`:816-1000`),
  `extendLastCommand`/`restoreDistanceCode` with NPOSTFIX=0/NDIRECT=0
  (`:572-615`), `maxCompressedLength` (`:61-75`, `N + 5*(N>>14) + 7`).
- `encode_match.zig`: `Window` (`:25-43`), H3 only (`:100-203`, bucket
  16, sweep mask 8, hash_len 5, `USE_DICTIONARY` absent), `findReferences`
  (`:428-...`: lazy search with `sr2.len = min(sr.len - 1, max_length)`,
  hardcoded for `quality < 5`; sparse `spree = 64`; score constants
  `135/30/base`), §5 length codes (`:245-290`), §4 distance prefix
  `prefixEncodeCopyDistance` at NPOSTFIX=0/NDIRECT=0 (`:292-306`),
  `computeDistanceCode` (`:308-323`), `Command`/`Commands`/`Matcher`
  (`:325-...`, `initCommand` `:342-358`). `Command` has both `copy_len`
  and `copy_len_code`, but `initCommand` sets them equal.
- `encode_huffman.zig`: general `createTree` (limit 15, deterministic
  Shell/insertion sort with tie-break), `convertBitDepthsToSymbols`,
  `writeHuffmanTree` RLE, `decideOverRleUse` — the general builder only.
- `Writer.zig`: `Buffer(window_wbits)` with fixed q3 sizing: ring
  `1 << (1+max(window,14))` + 16 KiB mirror, hash `[1<<16]u32`, commands
  `[max_commands]`, `Scratch`, 16 KiB staging, 64 KiB out; `chunk_len =
  encode.input_block_size` (`:29`), `ringSize` (`:39-43`),
  `Buffer` (`:49-67`), `default_window_wbits = 22`.
- `oracle.zig`: `encode <file> [quality]` parsed but quality ignored
  (`oracle.zig:11, 53-63`); `encode-stream <file> <wbits>`.
- `scripts/brotli_oracle.py`: decode sweep q0..q11 (pipe form), ring,
  window, file ladder q0/5/11, metadata, boundary, empty, truncation,
  corruption, Go encoder streams, q3 encode parity (file form, 48 rows
  including 22 boundary sizes), q3 Writer rows valid-only.

### 2.2 Per-quality delta

| quality | shared with q3 | new |
|---|---|---|
| q2 | `EncodeData`, `ShouldCompress`, command math, rollback, §5/§4 tables, `Window`, stream/MLEN bits | H2 hasher variant (single-slot bucket, dictionary shallow); **fast builder** (`BrotliBuildAndStoreHuffmanTreeFast` + static code-length/RLE tables); static q2 command/distance trees (59+28 bit patterns + 704/64 depths/bits); `BuildHistograms` variant + `StoreMetaBlockFast`; dictionary fast LUT (32,768-bucket hash table + cutoff transforms) + `initDictionaryCommand` delta/produced-length path; `chooseHasher` selection |
| q0 | BitWriter/Sink sizing, empty-last emission, `Window` not needed (direct input), fast builder (from q2), `StoreHuffmanTree` general for remapped command/distance trees | whole `compress_fragment.c`: fragment hash/table sizing (`GetHashTable` odd-shift rule, max 1<<15), `IsMatch` 5-byte, skip heuristic, 98,304/65,536 block loop + MLEN in-place patch, `ShouldMergeBlock`, `ShouldUseUncompressedMode`, whole-block rewrite, literal tree from raw input with sampling/weight tweak, 64+64 compact command alphabet remap, initial 448-bit command code, `kCmdHistoSeed`, 512-KiB CLI chunk model, forced WBITS ≥ 18 |
| q1 | same shared + q0's hash helpers/emit tables where identical | `compress_fragment_two_pass.c`: two-pass command/literal buffers, 128-KiB block loop, 8..17 table bits and `min_match` 4/6 by table, `ShouldCompress`, literal histo from literals, fresh per-block 64+64 trees (different remap from q0; seeds at 1/2/64/84), whole-call rewrite, 512-KiB chunk model, forced WBITS ≥ 18 |
| q4 | everything of q3 + `chooseHasher`/params/lgblock plumbing | H4 and H54 quickly hashers (same generic quickly hasher parameterized by bucket_bits/sweep_bits/hash_len/use_dictionary); dictionary fast path for H4; **block-splitter foundation**: histograms, `PopulationCost`/bit cost, plain `BlockSplitter`, `ClusterBlocks`/`cluster` (the greedy splitter's cluster step), `BrotliOptimizeHuffmanCountsForRle`, `StoreTrivialContextMap`, block split/type code tables and `BlockEncoder`, `BrotliStoreMetaBlock`; NPOSTFIX/NDIRECT still 0; meta-block merge without the symbol budget; UTF8 context mode bits 2; `EncodeContextMap` is not needed until q5 (q4's maps are trivial) |
| q5 | q4 stack | static context modeling decision (`ChooseContextMap`, `ShouldUseComplexStaticContextMap`, `DecideOverLiteralContextModeling`); `ContextBlockSplitter` + `MapStaticContexts`; `EncodeContextMap` (MTF + zero RLE + IMTF); context-aware `BrotliStoreMetaBlock` data loop (`StoreSymbolWithContext`, distance contexts, prev_byte tracking); chain hashers **H5, H58, H6, H68** and small-window **H40**; `PrepareDistanceCache` 4..16 entries + `BackwardReferencePenaltyUsingLastDistance`; lazy `sr2.len = 0` for q≥5; dictionary deep (2-bucket) fast path; `chooseHasher` branches |
| q6-q9 | q5 stack | `H41`, `H42` forgetful-chain variants; `ChooseHasher` fields for q6..q9 (`block_bits = q-1`, bucket 14/15, last 4/10/16, spree 512 at q9); q7 HQ-context gate (3-context map allowed); q9 `lgblock = min(18, lgwin)` → ring/staging/max-block parameterization; Writer.Buffer parameterization for lgblock |
| q10 | q4+ splitter/cluster/emission + q3 core | `ChooseDistanceParams` search + general NPOSTFIX/NDIRECT prefix/restore math + distance alphabet; H10 binary-tree hasher; `literal_cost` model; zopfli DP (`BrotliZopfliComputeShortestPath`, `UpdateNodes`, cost model, node creation, commands); HQ split (`BrotliBuildMetaBlock`: distance-param search, `BrotliSplitBlock` with iterations 3, `BrotliBuildHistogramsWithContext`, `BrotliClusterHistogramsLiteral`/Distance, `ChooseContextMode` + `BrotliIsMostlyUTF8`, clustered literal/distance maps); full static dictionary LUT + `BrotliFindAllStaticDictionaryMatches` + generator; memory/allocator |
| q11 | q10 stack | `BrotliCreateHqZopfliBackwardReferences`: precomputed match array, long-match skip, two `ZopfliIterate` passes with `ZopfliCostModelSetFromCommands`; `MaxZopfliCandidates 5`, `MaxZopfliLen 325`, `short_match_max_backward 64`; `SplitByteVector` 10 iterations |

### 2.3 Concrete files/modules to add in `src/brotli/`

Recommended split (names are proposals for the API sketch; the codec still
imports only `std`, `fastmem`, and in-repo relative imports):

1. `encode_params.zig` — `Level` enum/quality map, `Params`
   (quality, lgwin, lgblock, size_hint, distance params, hasher params),
   `sanitize`/`computeLgBlock`/`chooseHasher`, `windowBitsFor` move or
   reuse, `maxMetablockSize(lgwin, lgblock)`.
2. `encode_huffman.zig` extended — add `NodeFast`/`sortFast`/
   `buildTreeFast` (depth 14, comparator without tie-break), the static
   code-length/RLE tables and `storeStaticCodeLengthCode`, and q2's static
   command/distance depth/bits + 59/28-bit patterns (constants transcribed
   from `entropy_encode_static.h` with attribution).
3. `encode_dict.zig` + `encode_dict_data.zig` (generated) +
   `scripts/brotli_encoder_dict_gen.py` — fast hash table (32768 × u16 +
   32768 × u8) from the shipped dictionary and NDBITS, cutoff transform
   constants, `testStaticDictionaryItem`/`searchInStaticDictionary`; and
   for q10/11 the 32,768-bucket/31,705-entry `DictWord` LUT and
   `findAllStaticDictionaryMatches` port (the generator verifies its two
   tables against the C `dictionary_hash_inc.h` and `static_dict_lut_inc.h`
   at implementation time, then the committed output is what ships).
4. `encode_match.zig` — parameterize the scan (`findReferences`) by
   `Params`/hasher and add: generic quickly hasher covering H2/H3/H4/H54;
   chain hashers H5/H6/H58/H68 (`hasher_chain.zig` or a tagged union);
   forgetful chain H40/H41/H42 (`hasher_forgetful.zig`); binary tree H10
   (`hasher_binary_tree.zig`, q10/11); `initDictionaryCommand`
   (copy_len/copy_len_code delta); general distance prefix/restore.
5. `encode_blocks.zig` — `HistogramLiteral/Command/Distance`, population
   cost (`bit_cost`), `OptimizeHuffmanCountsForRle`, plain and context
   `BlockSplitter`, `SplitByteVector` (FindBlocks/ClusterBlocks),
   `cluster` (Combine/Remap/Reindex/ClusterHistograms), greedy
   `buildMetaBlockGreedy` and HQ `buildMetaBlock` split builders.
6. `encode_context.zig` — `ChooseContextMap`,
   `ShouldUseComplexStaticContextMap`, `DecideOverLiteralContextModeling`,
   `ChooseContextMode`, `isMostlyUTF8`, `MapStaticContexts`, context ID
   (reuse/share `command.zig`'s Luts), `CommandDistanceContext`.
7. `encode_bitstream.zig` (or grow `encode.zig`) — `storeMetaBlock`
   (block split codes, context maps with MTF/RLE, block encoders, data
   loop, `storeTrivialContextMap`, `encodeContextMap`),
   `storeMetaBlockFast`, `storeMetaBlockTrivial`, `storeUncompressed`,
   header/MLEN bits; keep `encode.zig` as the state machine/entry.
8. `encode_fragment.zig` (q0) and `encode_fragment_two_pass.zig` (q1) —
   whole fragment compressors plus shared fragment hash/emit tables; they
   call the fast builder from (2).
9. `encode_literal_cost.zig`, `encode_zopfli.zig` — q10/11 only.
10. `Writer.zig` — parameterize ring/mirror/staging by `lgblock` and
    window, quality-aware scratch/allocator (see §7 O2); `encode.zig`'s
    `State` dispatches by quality and accepts `Params`.
11. `oracle.zig` / `scripts/brotli_oracle.py` / `golden.zig` /
    `testdata/` / `src/brotli/README.md` / `AGENTS.md` per slice.

Reuse from the decoder: `dictionary.words`/`dictionary_data.ndbits` and the
transform tables (to generate encoder dictionary tables), `command.zig`'s
Lut0/Lut1/Lut2 (make them shared or move to a small `context_tables.zig`
so the encoder does not duplicate the CRC-pinned arrays), `decode.zig` as
the round-trip oracle in tests.

### 2.4 Memory and scratch implications

The C allocates per setup/block with `BROTLI_ALLOC`; a zero-allocation
caller-buffer translation is not size-neutral for the higher rungs.
Approximate resident scratch at window 22 (auto one-shot `lgwin` is often
smaller; worst-case sizes use `lgblock` 16/18):

| piece | q0/q1 | q2/q3 | q4 | q5-q8 | q9 | q10/q11 |
|---|---|---|---|---|---|---|
| ring + tail | none (fast path reads input directly) | `1<<(1+max(W,14))` + 16 KiB | `1<<(1+max(W,16))` + 64 KiB | same | tail 64 KiB (W≤16), 128 KiB (W=17), 256 KiB (W≥18) | same |
| hasher table | `GetHashTable`: ≤32 KiB (q0) / ≤512 KiB (q1) | 256 KiB | H4 512 KiB or H54 4 MiB | H58 1.3 MiB (q5) / 2.5 MiB (q6), H68 2.6 / 5.1 MiB, H5 1/2/8/16 MiB for q5/6/7/8 (small-file branch) | H5/H6 32 MiB (bucket 15 × 256) | H10 512 KiB buckets + forest `2 * min(1<<lgwin, input)` u32: 32 MiB at W22 (128 MiB at W24) |
| small-window hashers | — | — | — | H40 ~0.5 MiB (q5-6), H41 ~0.5 MiB (q7-8) | H42 ~1.25 MiB | — |
| commands | — | ~13k × 20 B | up to `max_len/8` × 20 B worst case | same | same | same |
| splitters/histograms | arenas ~10 KiB (q0) / ~10 KiB (q1) + 128 KiB command/literal bufs | — | ~histograms + block_ids + switch_signal per meta-block (KiB..MiB) | + context histograms | + 2-MiB block_ids/switch arrays at 8-MiB meta-block | + clustered histograms (up to 100×64 literal histos × ~1 KiB) |
| zopfli | — | — | — | — | — | nodes 16 B × (N+1), q10 `literal_costs` 4 B × N; q11 additionally `4*N*8` matches + 4 B×N; ~60 MiB for a 1.1-MiB block, ~hundreds of MiB at 16-MiB max meta-block |

Consequences: q4..q9 hash tables alone reach 32 MiB (q9 H6) at W22;
q10's forest is 32 MiB at W22 (128 MiB at W24) and the zopfli arrays are
O(meta-block bytes) with large constants. A comptime `Buffer(quality,
window)` would make the public type heap-MiB and unusable at W24. The
q0/q1 fragment path is small and can stay caller-buffer/stack like q3.

## 3. Byte-parity feasibility and recommendations

### 3.1 Determinism evidence

- The reference encoder is deterministic and build-stable: `bench/AGENTS.md`
  records q11 byte-identical across zig cc, FMA contraction on/off, and
  wasm32; this research reproduced 1.2.0 == 1.2.1 on 132 rows, local GCC
  16.2.0 build == flake 1.2.1 on 44 rows, and Go v1.2.6 == C at q10/q11 on
  the 1.2-MiB mixed row and all smaller W22 rows tested (§0.3, §1.3).
- There is no RNG, clock, address dependence, or thread dependence in the
  C encoder; the `MyRand` in the block splitter is a fixed 16807 LCG seeded
  7 (`block_splitter.c:75-79`).

### 3.2 Per-quality feasibility

- **q0, q1**: byte-pinnable by porting the two fragment files; deterministic
  integer hashing except `ShouldMergeBlock`/`ShouldCompress` double
  comparisons (`FastLog2` table + doubles). The 512-KiB CLI read loop and
  EOF corner are part of the pin.
- **q2**: byte-pinnable; small delta from q3 plus the fast tree builder,
  static trees, and fast dictionary. Risk is the fast builder's ties/sort
  and static tables.
- **q3**: landed and pinned.
- **q4-q9**: byte-pinnable by a faithful C port. Risks: block splitter /
  cluster / `PopulationCost` double arithmetic and tie ordering
  (`HistogramPairIsLess`), `BrotliOptimizeHuffmanCountsForRle` integer
  math, `ChooseContextMap`/complex-map double thresholds, chain hasher
  candidates including H68's tag filter, and size-hint branches (must set
  SIZE_HINT = input length for the one-shot).
- **q10, q11**: byte-pinnable in principle (Go v1.2.6 already reproduces
  q10/q11 bytes on the tested rows, including 1.2 MiB), but the most
  expensive port: H10 + zopfli DP + float cost model + HQ split/clustering
  + full static-dictionary LUT + NPOSTFIX/NDIRECT search, plus the memory
  blow-up of §2.4. Byte parity depends on matching float evaluation order
  in `ZopfliCostModel` (float32) and `BrotliPopulationCost` (double);
  cross-build stability recorded in `bench/AGENTS.md` is encouraging.
- **Go seat**: keep `NewWriterLevel` as the second family (valid-stream
  decode coverage and a reading companion); it is not a byte reference for
  q0-q4 or the H6 large-file branch (§1.3). `NewWriterV2` is a different
  encoder entirely and is not used by the oracle.

### 3.3 Parity risks (ranked)

R1. **Floating-point evaluation order** in `ShouldCompress` and the
  quality ≥4 heuristics. The existing q3 `shouldCompress` computes
  `byte_count * 7.92 / 13` (`encode.zig:618-640`) while C computes
  `bytes * 7.92 * (1.0 / 13.0)` (`encode.c:443-469`); these differ by 1-2
  ulps for ~35% of byte counts (e.g. bytes=3: `1.8276923076923075` vs
  `...77`), and the comparison is against `BrotliBitsEntropy`. It has not
  flipped on the corpus yet, but should be aligned to the C order when
  touching the encoder. The same class applies to `ChooseContextMap` /
  `ShouldUseComplexStaticContextMap` entropy thresholds, `BrotliPopulationCost`
  / `BrotliBitsEntropy`, `HistogramPairIsLess`, splitter diff thresholds,
  and the zopfli float cost model. Keep C operation order (no fused
  `@mulAdd` unless C contracts; `float` vs `double` types exact).
R2. **H68 vs H6 SIMD-variant selection**: the pinned GCC/Clang CLI uses
  H58/H68 at q5/q6 (and H40/41/42 at W≤16, H5/H6 at q7..q9). H58 is
  decision-equivalent to H5; H68's 8-bit tag filter can drop a 4-byte match
  whose bytes 4..7 differ, which scalar H6 would accept. A scalar H5/H6
  port could diverge on a crafted input at q5/q6 with SIZE_HINT ≥ 1 MiB and
  W ≥ 19. Implement H58/H68's tag behavior (same hash, tag = bits 41..48)
  for q5/q6, or gate on the oracle.
R3. **Fast builder** (`BrotliBuildAndStoreHuffmanTreeFast`): depth limit
  14, comparator without index tie-break, fixed 40-bit code-length code,
  and the static RLE tables are all parity-critical for q0/q1/q2; a naive
  reuse of the general builder will differ.
R4. **Tree/sort ties and table ordering**: `SortHuffmanTreeItems`'s
  insertion/Shell sort with the C comparator (`count`, then index
  descending) is already ported; keep the fast builder's distinct comparator
  (no tie-break) as written. Walk the block-splitter's `MyRand` sampling
  and `FindBlocks`/`ClusterBlocks` exact order; `BrotliStoreMetaBlock`'s
  first block switch skips the type code but still advances the type
  calculator (`brotli_bit_stream.c:760-791, 879-918`).
R5. **Size hint / window / lgblock**: q4+ behavior depends on SIZE_HINT
  (thresholds 1 MiB) and lgwin/lgblock (auto-window ladder, ComputeRbBits,
  MaxMetablockSize). The one-shot pin must set hint = input length (capped
  1<<30; 0 for empty) and auto window; the Writer cannot know total length
  up front, so it cannot be byte-pinned to the CLI file form (same split as
  q3 today). A quality-comptime Writer ring with the wrong tail size
  changes match decisions at block boundaries.
R6. **CLI read-loop corners**: 512-KiB reads (`kFileBufferSize = 1<<19`,
  `tools/brotli.c:1067`), EOF only on a short read, exact-multiple files
  producing an empty last meta-block when the last full block already
  flushed, and the empty-input pins (q0/q1 `33`, q2+ `a1 01`, library
  shortcut `06`) are part of the byte pin. q0/q1 chunk per read and call
  `BrotliCompressFragmentFast` directly; q2+ feed input blocks through the
  ring.
R7. **Ring wrap**: auto-window files have `ring = 2^(1+lgwin)` > 2×input,
  so only inputs above 33,554,432 bytes (auto lgwin caps at 24, ring 2^25)
  or a fixed smaller window if the API ever exposes one wrap; C's ring can
  then hold
  stale bytes where the flat-slice `Window.compare` returns 0. Add a
  >32-MiB parity row (or document the bound) before claiming parity there.
R8. **Dictionary table generation**: the fast Hash14 table's collision
  preference (shorter length, then smaller index) and the full LUT's
  dedup/bucket order (`static_dict_lut.c:25-192`) are wire-affecting; the
  generator must be diffed against the C tables at landing.
R9. **Provenance/version drift**: docs pin 1.2.0 while the flake now
  resolves 1.2.1; encoder source and CLI bytes are identical between them
  today, but the oracle only enforces `>= 1.2.0`. A future 1.2.x encoder
  change would silently move the pin; consider documenting the exact tag
  source of record and keeping the `c/enc` diff check as a note.

### 3.4 Recommended target set and landing order

Recommended target set: **byte-pin q0..q9** (all rungs with the fast/greedy
architecture), **leave q10/q11 out of the public `Level`/`quality` surface
as Unimplemented** until a dedicated optimal-parse milestone, unless the
product needs the last ~9% of output size immediately. Rationale: q0-q9
cover most of the ratio range (the RFC text's output is 95,942 bytes at q9
vs 88,206 at q11, so q9 is 8.8% larger) at 10-26x the speed (q9 23.5 MB/s
vs q10 2.4 and q11 0.9 MB/s, §0.3), and their port is roughly a third of
the q10/q11 work with a tenth of the memory risk; q10/q11 are still
realistically byte-pinnable later because the C is deterministic and Go
v1.2.6 reproduces their bytes.

Landing order (each slice byte-pinned to the CLI file form before the next):
1. **q2** — smallest delta from q3; lands the fast Huffman builder, static
   trees, fast dictionary, and quality plumbing (the parameter surface q4+
   reuse).
2. **q0** — one-pass fragment compressor; lands the fragment hash/emit
   machinery and fast builder use.
3. **q1** — two-pass fragment; shares q0's helpers; completes q0..q3.
4. **q4** — block-splitter foundation (H4/H54, greedy splitter, cluster,
   `BrotliStoreMetaBlock`, optimize counts, meta-block merge change).
5. **q5** — context modeling + chain hashers (H5/H58/H6/H68/H40) +
   context-map writer; the biggest single quality delta.
6. **q6-q9** — parameter/rung slices (H41/H42, q9 lgblock/spree, q7 gate);
   one slice each or grouped q6-7 and q8-9; each pinned independently.
7. **q10, then q11** — optional/deferred; if not scheduled, the API refuses
   them honestly (no class-pinned substitute).

Alternative order if speed-first slices are more valuable than ratio:
q0 → q1 → q2 → q4...; q2 is still recommended first because it is tiny and
unblocks the shared tree builder and dictionary tables.

### 3.5 Class-pinning vs Unimplemented

- The one-shot is byte-pinned per landed quality (CLI file form: auto
  window via `windowBitsFor(len)`, SIZE_HINT = input length); the streaming
  `Writer` stays valid-stream-only (decoded by CLI, Go, and ours), as q3's
  does today.
- Do **not** class-pin any unimplemented quality with a hand-rolled
  encoder: a "q11-class" stream would not match the reference's bytes,
  ratio, or behavior, and the house rule is that a quality is a ported
  class or absent (`brotli-encode-notes.md` EQ1/EQ3; the M9 rule "never a
  silent alias"). If q10/q11 are not scheduled, the numeric mapping refuses
  them (flate/zstd `Level.fromInt` returning `null`, or an explicit
  `error.Unimplemented` if the API takes a raw number).

## 4. Oracle extensions (`just brotli-oracle`)

Current lane (`scripts/brotli_oracle.py`, `src/brotli/oracle.zig`): decode
sweep 8 inputs × q0..q11 (pipe form), streaming walk, ring, window,
file-form decode ladder (q0/5/11 only), metadata, trailing, empty,
truncation, corruption, Go-encoder 40 streams; encode = q3 file-form
byte-parity (34 rows: 12 shapes + 22 boundary sizes) and Writer
valid-only rows. `oracle.zig` advertises
`encode <input-file> [quality]` but ignores the third argument
(`oracle.zig:11,53-63`), and `our_encode` in the Python script never passes
a quality (`scripts/brotli_oracle.py:109-113`).

Extensions:
1. **Harness**: make `brotli-oracle encode <input-file> <quality>` (and
   `encode-stream <input-file> <window-wbits> <quality>`) pass the quality
   through; use a quality-independent output cap (`maxCompressedLength` or
   CLI `BrotliEncoderMaxCompressedSize` + slack; verify each quality fits);
   cover the unimplemented-quality refusal row (harness exits 1 with the
   chosen error).
2. **Decode rows from CLI outputs at each quality**: the pipe sweep already
   covers q0..q11 on 8 inputs; extend the file-form lane (`cli_encode_file`)
   from q0/5/11 to all implemented qualities and add the ≥1-MiB shape file
   rows (q4 H54, q5-q9 H68/H6, q10/q11 H10) and a small-window file
   (≤65,520 B, q5-q9 H40/41/42) so every hasher branch decodes through
   one-shot and streaming `Reader`. Keep them in the oracle, not committed
   (except the chosen fixtures in §5).
3. **Encode parity rows per implemented quality**:
   - `sweep_inputs` (empty, text, random, rle, 30-kB long text, RFC text,
     brotli notes, AGENTS.md) × every landed quality, our stream equal to
     the CLI file form (the q3 pin generalized); also decode our stream
     through CLI, Go, and ours.
   - Corpus shapes at 32,768 and 65,536 (prose, words, text, html, skewlit,
     mixed, random, rle) × every landed quality; these hit the auto-window
     ladder, small-window hashers (32 KiB → W16), block splitter (prose/words
     64 KiB), context modeling, and dictionary.
   - Size-hint shapes ≥1 MiB (deterministic generated words/text, plus a
     mixed one): q4 H54, q5/q6 H68, q7-q9 H6, and the complex static context
     map at q5+. Keep runtime bounded: q10/q11 rows can be a smaller set
     (e.g., the 1.1-MiB generated word shape + RFC) because each is ~0.4-1 s.
   - Boundary ladder: reuse the 22 `boundary_sizes` from q3 (including 0,
     1008/1009, 16384, 65536, 98304, 131072, 262144, 524288, 524289) per
     landed quality, or a reduced ladder for q10/q11; assert WBITS per
     quality too (q0/q1 floor 18 vs auto 10..24).
   - Corners: empty (`33` for q0/q1, `a1 01` for q2+), one byte, all-random
     (ISUNCOMPRESSED at every quality), exact 512-KiB multiple (E9 corner),
     two consecutive encodes identical (determinism).
   - `Writer` rows: every landed quality × windows 10/16/22/24, decoded by
     CLI/Go/ours (valid-stream only, as today).
4. **Go seat**: leave `scripts/brotli_go/main.go` on `NewWriterLevel`
   (gives second-encoder decode coverage for q0..q11); do not use it for
   encode byte assertions (it diverges q0-q4 and H6 large-file, §1.3). If a
   second q10/q11 byte reference is wanted later, add a Go parity row for
   q10/q11 only on a few shapes (it matched C there).
5. **Version check**: keep `>= 1.2.0` with the comment; record the flake's
   resolved 1.2.1 and the c/enc-identical finding in the script docstring
   (O8).

## 5. Fixture inventory and new goldens

Existing (`src/brotli/golden.zig`, `testdata/`):
- Decode goldens from the CLI at multiple qualities: `cli_text_q1/q2/q5/
  q9/q11`, `cli_repeat_*`, `cli_run_*`, `cli_digits_*` (4 inputs × 5
  qualities = 20 streams, `golden.zig:633-862`), `cli_small_window`
  (`-q 9 -w 10`, `:700-712`), and `testdata/cli_golden_q9_w16.in` +
  `cli_golden_q9_w16.br.base64` (`-q 9 -w 16`, 34,382 → 8,192 bytes, the
  close-review mutant killer; provenance CLI 1.2.0). `empty_streams`
  includes WBITS 18 `33` (`golden.zig:138-158`), the q0/q1 empty pin.
- Encode pins in `encode.zig` tests: q3 empty `a1 01`, one-byte
  `21 00 00 04 41 03`, `maxCompressedLength`, round trips; the shared
  decode corpus in `fuzz.zig`.
- No committed streams at q0/q1/q2/q4/q6/q7/q8/q10 (decode or encode),
  and no encode golden for q4..q11 or for the ≥1-MiB size-hint branches.

New fixtures to pin (commit as `.base64` per the binary rule; small ones
can stay inline):
- Per landed quality (q0, q1, q2, q4, q5, q6, q7, q8, q9; q3 already has
  the smoke pins):
  * one compact `cli_golden_q{N}` stream over a small fixed shape that
    exercises the class, e.g. the 8,192-byte `oracle_common.SHAPES["text"]`
    (compressed size ~50-300 bytes at each quality; hits small-window
    hashers for q5-q9 and the q2 static/dictionary paths);
  * one larger block/context/dictionary fixture: a fixed 32,768- or
    65,536-byte shape (e.g. prose-65536 or words-65536) at that quality,
    base64
    (q0-q9 outputs are 13-25 KiB; ~18-33 KiB base64 each — feasible for a
    handful of anchor qualities; if every quality is too much, commit q4,
    q5, q9 and the 8 KiB per-quality rows, and hash-pin the rest);
  * one size-hint ≥1 MiB fixture: either a generated deterministic input
    recreated in the test with the stream's SHA-256 frozen (small test
    code, no 1 MB fixture), or one committed `big_words_1m` `.in`/
    `.br.base64` for q4/q5/q9 (compressed ~128-196 KiB base64 ~170-260 KiB
    each — heavier; the hash pin plus the oracle CLI row is the lighter
    route).
- q10/q11 (only if landed): one RFC-text or words-64KiB stream each with
  nonzero NPOSTFIX/NDIRECT and clustered context maps, following the
  `cli_golden_q9_w16` pattern if above the inline size.
- Unit tests should cite the format sections they prove: §9.2 (header,
  MLEN, uncompressed), §6 (block switches), §7.1/§7.3 (context modes and
  maps), §8 (dictionary references with produced length), §3.4/§3.5
  (simple/complex codes, tree depth), §10 (decode order) — per the repo's
  spec-first test rule.
- The oracle lane remains the exhaustive matrix; committed fixtures are
  the regression anchors that run without the CLI.

## 6. Slice plan (for implementation agents)

Each slice ends with `just test`, `just lint`, the brotli oracle lane
(quality rows), and a commit; review runs beside the correctness gate.
Files named are proposals; parent fixes the exact API in the README sketch
first.

### S1 — parameter plumbing + `q2`
- Files: `encode_params.zig` or additions to `encode.zig`;
  `encode_match.zig` (generic quickly hasher H2/H3); `encode_huffman.zig`
  (fast builder + static tables); `encode_dict.zig` + generated fast
  table/script; `encode.zig` (`StoreMetaBlockFast`, dispatch, threshold
  expression fix R1); `oracle.zig`/`brotli_oracle.py` quality parameter;
  `golden.zig`/`testdata/` q2 fixtures; README/AGENTS notes.
- Acceptance: `q3` parity unchanged; `q2` byte-identical to CLI file form
  on the shape/boundary/empty/1-byte/random/rle/corpus matrix and on a 64-KiB
  shape exercising both the ≤128-command static tree and >128 fresh-tree
  paths; dictionary shallow lookup exercised on words/prose; `maxCompressedLength`
  bounds q2 output; fuzz round-trip + sentinel; q2 decode of CLI streams.

### S2 — `q0` fragment
- Files: `encode_fragment.zig`; share fast builder; `encode.zig`/`Writer`
  dispatch; oracle q0 rows + fixtures.
- Acceptance: q0 byte-identical to CLI file form for empty (`33`), one
  byte, incompressible (uncompressed rewrite), 8 KiB text, 64 KiB
  shapes, RFC text, 512 KiB boundary multiples, rle; WBITS = max(auto,18);
  comment-metadata/decode rows pass; Writer q0 valid-stream rows.

### S3 — `q1` two-pass fragment
- Files: `encode_fragment_two_pass.zig`; shared fragment helpers; oracle
  q1 rows + fixtures.
- Acceptance: q1 byte-identical on the same matrix (empty `33`, 1 byte,
  incompressible, 131072-byte block boundary sizes, multiple blocks,
  512 KiB corner); WBITS floor 18; round trips.

### S4 — `q4` block-splitter foundation
- Files: `encode_blocks.zig` (histograms, bit cost, plain splitter,
  cluster, OptimizeHuffmanCountsForRle, greedy builder), `encode_bitstream.zig`
  (`storeTrivialContextMap`, block split codes, block encoder,
  `storeMetaBlock`, block switches), `encode_match.zig` (H4/H54, fast
  dictionary for H4), `encode_params.zig` (lgblock 16, merge without
  symbol budget, UTF8 mode, size_hint), `Writer` ring/mirror/lgblock
  parameterization and scratch/allocator decision (O2); oracle q4 rows
  (including ≥1 MiB H54 and 32 KiB/64 KiB shapes) + fixtures.
- Acceptance: q4 byte-identical to CLI across W16 small inputs (H4), 64-KiB
  prose (block split + trivial maps), 390-KiB RFC, ≥1-MiB (H54), random
  (uncompressed rollback), empty; decode both ways; sentinel; fuzz.

### S5 — `q5` context modeling + chain hashers
- Files: `encode_context.zig` (static map decisions, `MapStaticContexts`,
  context IDs), `encode_bitstream.zig` (`encodeContextMap` MTF/RLE/IMTF,
  context-aware data loop, distance contexts), `encode_match.zig` (H5, H58,
  H6, H68, H40; distance cache extension/penalties; lazy sr2=0; deep
  dictionary search), `encode_blocks.zig` (ContextBlockSplitter), oracle
  rows + fixtures.
- Acceptance: q5 byte-identical across the branch matrix: 8 KiB (H40),
  64 KiB prose/words (H58/H5 + simple/2/3 static maps), 390 KiB RFC,
  ≥1 MiB (H68/H6 + complex 13-context map if triggered); decode checks;
  context-map unit tests pinned to RFC §7.3; fuzz.

### S6 — `q6`–`q9` chain rungs
- Files: `encode_match.zig` (H41, H42; parameter table), `encode_params.zig`
  (bucket/block/last/spree q7 gate, q9 lgblock min(18,lgwin)), `Writer`
  ring/staging for lgblock up to 18; oracle rows per rung + fixtures.
- Acceptance: each of q6/q7/q8/q9 byte-identical on the same branch
  matrix (8 KiB → H41/H42; 64 KiB/390 KiB → H58/H5; ≥1 MiB → H68/H6),
  including the q9 512-byte literal-spree and lgblock-18 paths and q7
  3-context map; decode/round-trip.

### S7 — `q10` (deferred/optional) and `q11`
- Files: `encode_dict_data.zig` full LUT + generator + static dict match
  port; `encode_match.zig`/`hasher_binary_tree.zig` H10; `encode_zopfli.zig`,
  `encode_literal_cost.zig`; `encode_blocks.zig` HQ builder + NPOSTFIX/
  NDIRECT search + general prefix math; `encode_blocks.zig`/`encode_context.zig`
  clustered literal/distance maps + UTF8/SIGNED; allocator integration.
- Acceptance for q10: byte-identical on 8 KiB, 64 KiB words, RFC text,
  ≥1 MiB mixed (NPOSTFIX/NDIRECT path, clustered maps, full dictionary
  transforms), empty/random; q11: same matrix plus the two-pass zopfli and
  10-iteration split; memory use documented and bounded by the chosen
  allocator contract; fuzz round-trip; decode of CLI streams.

## 7. Open decisions for the parent (ranked)

**O1 — The quality API (and window) on `encode`/`Writer`.** The house
precedent is flate/zstd: `Options { level: Level }` with a `Level =
enum(u8)` of implemented classes and `fromInt(number) ?Level` for numeric
boundaries, default `.{}` (`src/flate/encode.zig:1407-1450`,
`src/zstd/encode.zig:41-67`). Brotli currently has no options parameter:
`encode.compress(source, target)` and `Writer.init(window_wbits, output,
buffer)`, though `root.zig:28` already mentions `encode.Options` (stale
doc). Decide: (a) `encode.Options { level: Level }` with `@"0"`..`@"11"`
or `@"q0"`.. names, default q3 (preserves existing bytes and speed) vs q11
(CLI default, 100× slower), and a matching quality parameter on
`Writer.init`; or (b) keep q3 as the only default and add
`compressLeveled`/a raw numeric quality that returns `error.Unimplemented`
for unimplemented rungs. **Recommend (a)** with default `q3` and a
`Level` enum gaining tags as slices land (no silent aliases; `fromInt`
returns null for absent rungs). Also decide whether one-shot exposes an
explicit window (today it is auto; explicit window would let CLI `-w` rows
pin H40/H41/H42 on large input, though auto windows already cover the
small-window branch via ≤65,520-byte inputs).

**O2 — Memory ownership for quality ≥ 4 (the blocker).** A caller-owned
`Buffer(quality, window)` cannot stay small: q5-q9 hasher tables are
1-32 MiB at W22 (H5/H6 q9 = 32 MiB; H68 q6 = 5 MiB), q10/q11 add H10's
forest (32 MiB at W22, 128 MiB at W24) and O(meta-block)-byte zopfli
arrays (tens of MiB per MiB, hundreds at max meta-block), plus splitter
histograms and a command buffer up to `max_length/8` entries. Options:
(a) keep q0-q3 zero-allocation and give q4+ an allocator (setup-time /
arena) on `Options` or `compressBuffered`/`Writer.init`; (b) a tiered
caller-buffer schema (`EncoderScratch(quality, window)` or separate
hasher/block buffers) — honest but puts huge types on callers; (c) cap
window/meta-block size for high qualities. **Recommend (a)** as the house
"setup allocation documented at the API" pattern (`plan.md` "Memory and
ownership"), with q0-q3 remaining allocation-free; decide whether the
allocator is an `Options` field, an arena type, or `compressBuffered`
analogues. This gates every slice from S4 on; S1-S3 can land without it.

**O3 — Target set, order, and what is Unimplemented.** Recommend landing
q0-q9 byte-pinned (order in §3.4) and deliberately leaving q10/q11 out
(refused through `Level.fromInt`/`error.Unimplemented`) until a scheduled
optimal-parse milestone; no class-pinned substitutes. If the product
demands q11, schedule q10→q11 as its own milestone with the O2 memory
answer settled first.

**O4 — The parity pin details.** Keep the q3 precedent: the one-shot is
byte-identical to the CLI *file* form (`brotli -q N -c FILE`: auto window
from `windowBitsFor(len)`, SIZE_HINT = input length capped 1<<30, CLI
512-KiB read loop/EOF corner); `Writer` streams are valid-stream-only
(decoded by CLI/Go/ours), not byte-pinned, because its size hint and block
boundaries are its own. For q0/q1, decide whether the streaming Writer
uses the same fragment algorithm (expected) or stays q3-only until later;
either way the README states which forms are byte-pinned.

**O5 — `maxCompressedLength` per quality or shared.** q3's bound is
`N + 5*(N>>14) + 7`; C's `BrotliEncoderMaxCompressedSize` is
`N + 4*(N>>14) + 6` (input 0 → 2), and the CLI/our stream can exceed
§11.1's bound. The oracle harness and `compress` need a cap valid for every
implemented quality. **Recommend** keeping one conservative
`maxCompressedLength(input_len)` if slice tests prove it bounds q0-q9 (or
making it take the level once measured); add fuzz/oracle assertions for
each quality rather than assuming q3's formula.

**O6 — Align `ShouldCompress`'s threshold arithmetic with C (R1).** Change
`byte_count * 7.92 / 13` to C's `(byte_count * 7.92) * (1.0/13.0)` (or
whatever exact order matches) as part of the first quality slice; it is a
latent q3 parity risk too (not observed to flip on the corpus). Similarly
audit every new double/float expression against the C order.

**O7 — Fixture budget/strategy.** Decide how many committed
`.base64` goldens per quality: full per-quality 64-KiB streams (~20-35 KB
base64 each) vs compact 8-KiB rows per quality plus one anchor 64-KiB
fixture for q4/q5/q9 and SHA-256 pins for ≥1-MiB generated shapes (the
oracle covers the exhaustive matrix). **Recommend** per-quality compact
golden + anchor 64-KiB fixtures for the splitter/context classes + hash
pins for the size-hint ≥1-MiB rows, keeping the repo text-only and light.

**O8 — Provenance drift** (brotli 1.2.0 in docs vs flake's resolved 1.2.1).
Record the flake's resolved version and the `c/enc` identity finding in
`THIRD_PARTY.md`/`AGENTS.md`/oracle docstring; either keep the `>=1.2.0`
floor with the note or pin the source-of-record tag in docs. **Recommend**
document both tags and keep the oracle floor plus the CLI 1.2.0-vs-1.2.1
identity note.

**O9 — Go seat role and runtime.** Keep Go `NewWriterLevel` as a
decode/valid-stream second reference; add a q10/q11-only parity row only
if desired (it matched C there). For the oracle's new quality sweep, decide
whether q10/q11 (if ever landed) get the full shape matrix or a reduced
one (each q11 encode is ~0.4-1 s on 1 MB).

**O10 — Writer buffer exports for the higher qualities.** If O2=(b) is
chosen, the exported named buffer types (`Writer.Buffer`, `DefaultBuffer`)
must be parameterized or replaced; if O2=(a), document the setup
allocation on `Writer.init` and keep `Buffer(window_wbits)` sized for the
caller-owned ring/staging only (with lgblock-dependent tail now, so the
comptime type's byte figures in README/tests change for q4+). Decide the
compatibility story for `Writer.Buffer(22)`'s current 9,097,172-byte
figure and the `@sizeOf` pins.

## 8. Residual risks and what was not measured

- q10/q11 parity was not ported or fuzzed here (research only); the Go
  match on `mixed-1.2M` is evidence of reproducibility, not a port test.
- The H68 tag-filter corner (R2) was not observed to change bytes on the
  tested rows; it is a theoretical divergence until the port reproduces
  H68 exactly or the oracle rules it out.
- Large one-shot wrap (>32 MiB at W24) was not run; the flat-slice
  `Window` would need the ring semantics or a documented bound.
- The CLI's 512-KiB/EOF corner was verified only through the existing q3
  oracle boundary rows and source reading; new qualities need their own
  boundary rows.
- Reference timings in §0.3 are one machine's reference curve; they price
  the ladder, not our implementation. Fleet numbers come later.
