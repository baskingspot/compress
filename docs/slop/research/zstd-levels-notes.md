# zstd encoder levels: research notes

The research stage for raising the zstd encoder above the landed levels 1
(`ZSTD_fast`) and 3 (`ZSTD_dfast`). This file is the single research
deliverable for that work; no source code is written here.

**Headline recommendation.** Land **2 and 4** first (they finish the
fast/dfast band, but see the strategy switches: 2 is dfast for the
`<= 256 KiB` class and 4 is greedy for the `<= 256 KiB` and `<= 16 KiB`
classes, so 4 is not a pure parameter row), then **5-10**, then **11-12**
(which bring the `btopt` optimal parser in through the `<= 16 KiB` class),
**13-15** (which bring the post-sequence block splitter, `btultra`, and the
Huffman optimal-depth search), and **16-19** (`btultra2`'s two-pass first
block).  **Leave 20-22 `error.Unimplemented`** unless the parent explicitly
wants the `--ultra` range: their default-row window logs are 25-27 (32-128
MiB, past RFC 8878's 8-MiB encoder recommendation and past this package's
8-MiB `Reader` default), their tables are 160-640 MiB, and level 22
auto-enables LDM on pipe input or any source over 64 MiB.  Dictionary
parity for levels 4-12 has a separate blocker: the CLI sets
`ZSTD_c_enableDedicatedDictSearch = 1`, which changes the output for
greedy/lazy/lazy2 (verified byte-for-byte at level 6), and a DDS CDict at
level 12 is about 176 MiB.  The buffer/ownership API and the dictionary
match-state architecture must be settled before the 5-12 slices; both are
ranked decisions in §9.

## 0. Provenance and method

- **Reference C source**: `facebook/zstd` **v1.5.7**, cloned from
  `https://github.com/facebook/zstd` at tag `v1.5.7` (annotated tag
  `ac66b19e6bd6b83238bf008eecc1298105298532`, dereferenced commit
  `f8745da6ff1ad1e7bab384bd1f9d742439278e99`, date 2025-02-18) into
  `/tmp/zstd-levels-research/zstd-c`.  The tree is dual-licensed
  **BSD-3-Clause / GPL-2.0** (`LICENSE` = BSD-3, `COPYING` = GPL-2,
  "You may select, at your option, one of the above-listed licenses"); all
  reading and probing here was under BSD-3-Clause.  The scratch tree
  (including the clone) was deleted at the end of this stage; the flake's
  `zstd` 1.5.7 (`/nix/store/...-zstd-1.5.7-bin/bin/zstd`) remains the
  runnable oracle.
- **Files read** (paths below are relative to the `facebook/zstd` root
  unless prefixed `src/zstd/`): `lib/compress/clevels.h` (all 4 tables),
  `lib/compress/zstd_compress_internal.h` (params/strategy/structs, hash
  functions, `ZSTD_minGain`, short-cache tags), `lib/compress/zstd_fast.c`
  (both variants + dict variants), `lib/compress/zstd_double_fast.c`,
  `lib/compress/zstd_lazy.c` (DUBT/btlazy2, HC chain, row matcher, lazy
  generic, segmentation/extDict and DDS), `lib/compress/zstd_opt.c` and
  `zstd_opt.h` (btopt/btultra/btultra2, price model, tree/HC3),
  `lib/compress/zstd_compress.c` (table selection/adjust, CDict paths, block
  emission, splitters, post-block splitter, frame chunking),
  `lib/compress/zstd_preSplit.c`, `lib/compress/zstd_compress_literals.c`,
  `lib/compress/zstd_compress_sequences.c`, `lib/compress/huf_compress.c`,
  `lib/compress/fse_compress.c`, `lib/compress/zstd_compress_superblock.c`
  (entropy estimator), `lib/compress/zstd_ldm.c`, `lib/compress/zstdmt_compress.c`,
  `lib/compress/huf.h`, `lib/common/fse.h`, `lib/zstd.h`,
  `programs/zstdcli.c`, `programs/fileio.c`, and the `tests/` tree.
- **No new spec was vendored**: `docs/specs/rfc8878-zstd.txt` is already the
  verbatim RFC 8878 copy (provenance in `docs/specs/README.md`); the level
  research adds no spec file and edits no shared file.
- **Current tree read**: `docs/slop/plan.md`, `src/zstd/README.md`,
  `src/zstd/AGENTS.md`, `src/zstd/encode.zig`, `match_compress.zig`,
  `dfast_compress.zig`, `block_compress.zig`, `split_compress.zig`,
  `literals_compress.zig`, `sequences_compress.zig`, `Writer.zig`,
  `Dictionary.zig`, `oracle.zig`, `scripts/zstd_oracle.py`,
  `scripts/zstd_klauspost/main.go`, `docs/slop/research/zstd-encoder-notes.md`,
  `zstd-notes.md`, `level-ratio-notes.md`, `docs/specs/rfc8878-zstd.txt`.
  Tree HEAD at research time: `3ebffa6` (plan commit; working tree had only
  two unrelated untracked docs/specs files from sibling lanes).
- **What was run** (every measured/verified claim below names its command):
  - pinned `zstd` CLI v1.5.7: `--show-default-cparams` across levels 1-19
    (and `--ultra` levels 20-22) on sparse files of 16 KiB, 128 KiB,
    256 KiB, 1 MiB, 8 MiB, 64 MiB, 128 MiB, 2 GiB; `-{level} -c` over
    shapes at levels 1-19 with a small block/type frame walker;
    `-{level} -c` vs `--single-thread`/`-T1`/`-T2`/`-T4` determinism and
    chunking runs on 10 MiB RFC-7932-class text; `-D` compression and
    `--train` dictionary experiments; `-22 --ultra` pipe vs file.
  - CPython **3.14.10** `compression.zstd` (libzstd 1.5.7) was imported to
    record the decoder wrapper version; the oracle script uses it only as a
    decoder reference, and no new decoder API behavior was needed beyond
    existing oracle rows.
  - a scratch C probe linked against `libzstd.a` built from the v1.5.7
    checkout (`make -C lib libzstd.a`): printed `ZSTD_estimateCCtxSize` for
    levels 1-22, `ZSTD_getCParams` for boundary sizes and unknown source,
    and compared forced `ZSTD_c_enableDedicatedDictSearch`,
    `ZSTD_c_useRowMatchFinder`, `ZSTD_c_splitAfterSequences`, and
    `ZSTD_c_blockSplitterLevel` against the auto resolutions.
  - our current encoders were read (`match_compress.zig`,
    `dfast_compress.zig`, `block_compress.zig`, `literals_compress.zig`,
    `sequences_compress.zig`, `split_compress.zig`, `encode.zig`,
    `Writer.zig`, `Dictionary.zig`) but not rebuilt/run here; no repo-wide
    test/lint was run in this research stage (the existing level-1/3 pins
    are taken from the landed code/README as stated).  The claim that
    level 4 needs greedy and level 2 needs dfast at 256 KiB is proved
    independently from the C `clevels.h` and CLI cparams.
  - `git describe`: `v1.5.7`; `zstd --version`: `*** Zstandard CLI (64-bit)
    v1.5.7, by Yann Collet ***`; `zig version`: `0.17.1`; Go module pin
    `scripts/zstd_klauspost/go.mod`: `github.com/klauspost/compress
    v1.18.1-0.20250402062133-8df4d013ff17`.
  - Host: aarch64 Linux (NixOS), 8 logical cores; CLI default threads here
    = `max(1, min(4, cores/4))` = 2 (`programs/zstdcli.c:46-47,1334-1340`).
- **Scratch**: `/tmp/zstd-levels-research/` (source clone, libzstd build,
  C probes, generated shapes/outputs, all under ~10 MB beyond the clone);
  removed before handoff.
- **Current API state vs plan wording (factual note for the parent)**:
  `src/zstd/encode.zig:41-54` today defines
  `Level = enum(u8){@"1"=1,@"3"=3}` and `Options.level: Level = .@"1"`;
  `encode.Error` is only `error{BufferTooSmall}` (`encode.zig:69-72`), and
  unimplemented numbers are unrepresentable (`Level.fromInt` returns
  `null`).  `docs/slop/plan.md`'s M9 paragraph says the numeric scheme
  retired the enum in `ff22a95`, but `git show ff22a95` changed only docs
  and `82d9f35` ("the last numeric encoder options go") actually switched
  the options *to* the enum.  The parent must reconcile that before the API
  sketch; §9 ranks it.

## 1. Format scope: what the RFC fixes and what it leaves to the encoder

All compression levels produce the same RFC 8878 format; **RFC 8878 does
not define compression levels, strategies, or the reference's parameter
tables**.  That is an open question the spec leaves unstated (§10): the
level table and every "level N" behavior below come from the reference
implementation (v1.5.7), not from the RFC.  The RFC is the conformance
contract for the bytes each level emits.  The full encoder compliance
matrix is already `zstd-encoder-notes.md` §1.1 (`ZE1-ZE23`); the levels
raise what the existing pipeline exercises, not new wire elements.

### 1.1 Wire-level element inventory (unchanged elements, level interplay)

| Element | Spec cite (`docs/specs/rfc8878-zstd.txt`) | How higher levels engage it |
|---|---|---|
| Magic_Number + Frame_Header_Descriptor + Window_Descriptor | §3.1.1.1, §3.1.1.1.1, §3.1.1.1.2 | Window log rises with the default row: W19→W20 (level 2), W21 (levels 3-8), W22 (9-16), W23 (17-19), W25-27 (20-22, `--ultra` only). Descriptor is `(windowLog-10)<<3`, mantissa 0; single-segment exactly when `Window_Size >= Frame_Content_Size` (same rule as today, `encode.zig:352-398`). |
| Dictionary_ID + Frame_Content_Size | §3.1.1.1.3, §3.1.1.1.1.6, §3.1.1.1.4 | Unchanged; dictionary path sizing at higher levels changes which tables attach/copy, not header forms. |
| Block_Header and block chain | §3.1.1.2 | Pre-block splitting changes block boundaries (fast uses `fromBorders`; dfast and above use chunk splits); post-sequence splitting (btopt+ with W≥17) emits multiple compressed/raw/RLE blocks from one parser block.  Raw/RLE/Compressed header encoding unchanged. |
| Literals_Section (Raw/RLE/Compressed/Treeless) | §3.1.1.3.1, §3.1.1.3.1.1, §3.1.1.3.1.2 | Modes stay valid; strategy switches change the minimum literal floor (64→32→16→8 at btopt/btultra/btultra2), disable the small-input `preferRepeat` shortcut at strategy ≥lazy, and add the HUF optimal-depth search at btultra+. |
| Sequences_Section (nbSeq forms, modes, FSE tables, bitstream) | §3.1.1.3.2, §3.1.1.3.2.1, §3.1.1.3.2.2 | Strategy ≥lazy replaces the fast mode heuristic with the integer cost comparison (`basic`/`repeat`/`weighted` FSE); greedy keeps the heuristic with `mult = 10 - 3 = 7`. Accuracy caps and bitstream order unchanged. |
| Sequence execution and Repeat_Offsets | §3.1.1.4, §3.1.1.5 | Every finder/parser and the post-splitter's offcode reconciliation must keep repeat offsets consistent; the strict decoder's offset<Window_Size rule still holds (§3.1.1.4). |
| Content_Checksum (XXH64 low 32 bits) | §3.1.1 | Unchanged; post-splitter emits several blocks whose decoded bytes must all fold in order. |
| Formatted dictionary content/entropy/repcodes | §5 | Dictionary tables for new strategies (DDS buckets, row tags, chain trees, optimal parser symbol-cost seeding) and attach/copy cutoffs; §5's dictionary expiry boundary applies at every level. |

### 1.2 Requirements matrix (normative lines the new levels touch)

Existing `ZE` rows in `zstd-encoder-notes.md` §1.1 are the full list; the
rows below are the ones whose enforcement must be re-proved per finder and
per splitter path.

| ID | Requirement (must-strength from the spec, not weakened) | Spec cite | New-level touchpoint |
|---|---|---|---|
| ZL1 | "A compliant compressor must produce … a frame that a compliant decompressor can decode" — output must be a valid frame/block chain; each frame "must have at least 1 block". | `docs/specs/rfc8878-zstd.txt` §3.1 (lines 181-183), §3.1.1.2 (line 477) | Every finder/parser, pre-splitter, and post-splitter emission. |
| ZL2 | "Block_Size is limited by Block_Maximum_Size", the smallest of Window_Size and 128 KB, constant per frame, applicable to both decompressed and compressed block size. | §3.1.1.2.4 (lines 557-575) | Split block pieces must stay ≤ Block_Maximum_Size; W14/≤16 KiB classes have Block_Maximum_Size 16 KiB; post-splitter partitions still obey it. |
| ZL3 | "All offsets leading to previously decoded data must be smaller than Window_Size". | §3.1.1.4 (line 1205) | All finders bound candidates by lowest valid index; higher levels use W22/W23 windows and larger chain/tree tables; our strict decoder's T12 rule is the fail-closed reading. |
| ZL4 | Offset/offset_value semantics and repeat-offset update rules (Table 18's ll0 shift). | §3.1.1.5 | Lazy matcher's rep pre-checks at `ip+1`, post-splitter's `ZSTD_seqStore_resolveOffCodes` rep reconciliation, and opt parser's rep history must agree with the decoder. |
| ZL5 | Literals/sequences section forms and the four modes; Reserved bits in the sequence header "must be all zeroes"; in sequences, FSE_Compressed_Mode "must not be used when only one symbol is present" (RLE_Mode should be used); FSE budget rules. | §3.1.1.3.1, §3.1.1.3.2, §3.1.1.3.2.1 (lines 886-930) | Strategy ≥lazy's cost model must still pick only valid modes for the actual alphabet (e.g. Predefined not allowed when an offset code >28 appears); existing `sequences_compress` already enforces the single-symbol RLE/Predefined choice for fast, and the cost-model path must preserve it. |
| ZL6 | Literals Huffman "prefix code must not exceed a maximum code length" of 11 bits (`LitHufLog`). | §4.2.1 (line 1537) | `HUF_flags_optimalDepth` at btultra+ probes table logs up to the same 11-bit cap; never accept the C decoder's 12-bit leniency on encode. |
| ZL7 | FSE accuracy log limits: LL 9, ML 9, OF 8; Table 20 descriptions; two or more symbols for FSE mode. | §3.1.1.3.2.1 Table 15, §4.1.1 (line 1372) | Cost-model selection must compare only legal modes; `FSE_repeat_check` tables can never be used as a Repeat unless budget-valid. |
| ZL8 | Dictionary content is addressable while decoded total ≤ Window_Size, and inaccessible after; repeat offsets in dictionary header are < dictionary size. | §5 (lines 1825-1845) | New dictionary paths must not emit offsets past the §5 boundary (existing `Dictionary` parse and `block_compress.Dict` enforce the content side; attach/CDict table fills must preserve it). |
| ZL9 | Recommendation only (not a MUST): decoders support windows up to 8 MB, and encoders should not generate frames requiring Window_Size >8 MB. | §3.1.1.1.2 (lines 407-412) | Levels 20-22's default rows W25/W26/W27 exceed it on large/pipe input; levels 1-19 stay ≤W23 = 8 MiB. |
| ZL10 | "If the compressed block is larger than the uncompressed one, sending the uncompressed block … is recommended" (recommendation, not a MUST). | §3.1.1.2.4 (lines 573-576) | C's `ZSTD_minGain` shifts at btultra/btultra2 (`size>>7`/`size>>8`), making the compressed-vs-raw margin tighter; still legal, and the existing `minGain` safety bound keeps compressed content within single-segment block bounds. |

## 2. The level map

### 2.1 Source, size classes, and adjustment order

The four tables are `ZSTD_defaultCParameters[4][23]` in
`lib/compress/clevels.h:25-130`.  Table selection is
`lib/compress/zstd_compress.c:7734-7780`:

- `rSize = srcSize + dictSize` (unknown source: `UNKNOWN`, except
  `unknown && dictSize > 0` adds `dictSize + 500`, which wraps to
  `dictSize + 499`; unknown with no dict stays `UNKNOWN`).
- `tableID = (rSize <= 256 KB) + (rSize <= 128 KB) + (rSize <= 16 KB)`:
  table 0 is the "default" for `> 256 KB`, table 1 is `<= 256 KB`, table 2
  is `<= 128 KB`, table 3 is `<= 16 KB`.  Boundaries are inclusive on the
  smaller class (`131072` bytes is class 2; `131073` is class 1).
- Row is the level number 1-22 (row 0 is the base for negative levels, out
  of scope).  Level 0 maps to default level 3; negative levels rewrite
  `targetLength` only.

Then `ZSTD_adjustCParams_internal` (`zstd_compress.c:1473-1603`) refines the
row in this exact order (verified against CLI `--show-default-cparams` and
the C probe):

1. `srcSize`/`dictSize` mode adjustments: `createCDict` turns an unknown
   source into 513 bytes; `attachDict` sets `dictSize = 0`.
2. Window shrink: if `srcSize <= (1<<30)` and `dictSize <= (1<<30)`, compute
   `srcLog = max(HASHLOG_MIN=6, highbit(srcSize+dictSize-1)+1)` and clamp
   `windowLog = min(windowLog, srcLog)`.  Unknown source skips this.
3. When source is known: `dictAndWindowLog = ZSTD_dictAndWindowLog(windowLog,
   srcSize, dictSize)` (`zstd_compress.c:1435-1465`; grows to cover
   dictionary + window if the window does not already cover both, capped at
   31).  `chainLog` clamps via `cycleLog(chainLog, strategy)`:
   `cycleLog = chainLog - (strategy >= btlazy2 ? 1 : 0)`; if
   `cycleLog > dictAndWindowLog`, `chainLog -= cycleLog - dictAndWindowLog`.
   `hashLog` clamps to `dictAndWindowLog + 1`.
4. `windowLog` floors at `ZSTD_WINDOWLOG_ABSOLUTEMIN = 10`.
5. If row match finder is used (conservatively assumed for the clamp:
   strategy greedy..lazy2), `rowLog = clamp(searchLog,4,6)` and
   `hashLog <= (32 - 8) + rowLog = 24 + rowLog`; never binding on the stock
   table rows (max H23 with rowLog≥4 gives 28+).
- `ZSTD_cycleLog` (`zstd_compress.c:1423-1429`) is the subtle one: btlazy2
  and all bt strategies reserve a factor-2 tree in the chain table, so
  their chain log is one larger than an HC chain of the same node count.
  This is why the default table's level 15 row is `C23` (a 64 MiB chain
  table of 2^23 u32) while level 12 lazy2's `C22` is 16 MiB.

`--show-default-cparams` calls `ZSTD_getCParams(level, fileSize, dictSize)`
and prints these adjusted values (`programs/zstdcli.c:708-723`), which is
the direct verification hook.  I ran it for levels 1-19 on sparse files at
16 KiB, 128 KiB, 256 KiB, 1 MiB, 8 MiB, 64 MiB; the output matches the
tables below plus the adjustment rules.  Boundary examples that prove the
strategy switches:

| level | 16 KiB file | 128 KiB file | 256 KiB file | 1 MiB file |
|---:|---|---|---|---|
| 1 | W14 C14 H15 S1 L5 fast | W17 C12 H13 S1 L6 fast | W18 C13 H14 S1 L6 fast | W19 C13 H14 S1 L7 fast |
| 2 | W14 C14 H15 S1 L4 **fast** | W17 C13 H15 S1 L5 **fast** | W18 C14 H14 S1 L5 **dfast** | W20 C15 H16 S1 L6 **fast** |
| 3 | W14 C14 H15 S2 L4 dfast | W17 C15 H16 S2 L5 dfast | W18 C16 H16 S1 L4 dfast | W20 C16 H17 S1 L5 dfast |
| 4 | W14 C14 H14 S4 L4 TL2 **greedy** | W17 C17 H17 S2 L4 **dfast** | W18 C16 H17 S3 L5 TL2 **greedy** | W20 C18 H18 S1 L5 **dfast** |
| 5 | W14 C14 H14 S3 L4 TL4 **lazy** | W17 C16 H17 S3 L4 TL2 **greedy** | W18 C17 H18 S5 L5 TL2 **greedy** | W20 C18 H19 S3 L5 TL2 **greedy** |
| 6 | W14 C14 H14 S4 L4 TL8 **lazy2** | W17 C16 H17 S3 L4 TL4 **lazy** | W18 C18 H19 S3 L5 TL4 **lazy** | W20 C18 H19 S3 L5 TL4 **lazy** |
| 9 | W14 C15 H14 S5 L4 TL8 **btlazy2** | W17 C16 H17 S5 L4 TL8 **lazy2** | W18 C18 H19 S5 L4 TL8 **lazy2** | W20 C20 H21 S4 L5 TL16 **lazy2** |
| 11 | W14 C15 H14 S3 L4 TL12 **btopt** | W17 C17 H17 S5 L4 TL8 **btlazy2** | W18 C18 H19 S5 L4 TL12 **btlazy2** | W20 C20 H21 S6 L5 TL16 **lazy2** |
| 13 | W14 C15 H14 S5 L3 TL32 **btultra** | W17 C18 H17 S3 L4 TL12 **btopt** | W18 C18 H19 S4 L4 TL16 **btopt** | W20 C21 H21 S4 L5 TL32 **btlazy2** |
| 16 | W14 C15 H15 S5 L3 TL48 **btultra2** | W17 C18 H17 S6 L3 TL128 **btultra** | W18 C19 H19 S6 L3 TL128 **btultra** | W20 C21 H21 S5 L5 TL48 **btopt** |
| 19 | W14 C15 H15 S8 L3 TL256 **btultra2** | W17 C18 H17 S5 L3 TL256 **btultra2** | W18 C19 H19 S8 L3 TL256 **btultra2** | W20 C21 H21 S7 L3 TL256 **btultra2** |

**Explicit answer to the 2/4 question**: **neither 2 nor 4 is a pure
parameter change at every size class.**

- **Level 2**: fast in the default, `<= 128 KiB`, and `<= 16 KiB` classes;
  **dfast** in the `<= 256 KiB` class (`clevels.h:56`).  Its fast rows also
  need `minMatch = 4` for the `<= 16 KiB` class (`clevels.h:108`), which the
  current fast scan does not instantiate.
- **Level 4**: dfast in the default and `<= 128 KiB` classes; **greedy** in
  the `<= 256 KiB` and `<= 16 KiB` classes (`clevels.h:58,110`).  The
  greedy rows have `targetLength` 2 and (at W18) row match finder; the
  `<= 16 KiB` greedy row has W14 so it uses the hash-chain finder.  This
  corrects the earlier `level-ratio-notes.md` §2.1/§2.4 shorthand that
  called level 4 "the same strategy with wider tables": that is true only
  in the default and 128 KiB classes.

### 2.2 Full tables (all size classes; values are the unadjusted rows)

Source: `lib/compress/clevels.h:25-130`; table bytes are the worst-case
finder tables for the row (computed below; for a concrete small source the
adjustment step may shrink hash/chain widths).  `W C H S L TL` = windowLog,
chainLog, hashLog, searchLog, minMatch, targetLength; strategy is the C
enum (1 fast, 2 dfast, 3 greedy, 4 lazy, 5 lazy2, 6 btlazy2, 7 btopt,
8 btultra, 9 btultra2).

#### default: `srcSize > 256 KB` (`clevels.h:26-51`)

| level | W | C | H | S | L | TL | strategy | finder tables |
|---:|---:|---:|---:|---:|---:|---:|---|---:|
| 1 | 19 | 13 | 14 | 1 | 7 | 0 | fast | 64 KiB |
| 2 | 20 | 15 | 16 | 1 | 6 | 0 | fast | 256 KiB |
| 3 | 21 | 16 | 17 | 1 | 5 | 0 | dfast | 768 KiB |
| 4 | 21 | 18 | 18 | 1 | 5 | 0 | dfast | 2.00 MiB |
| 5 | 21 | 18 | 19 | 3 | 5 | 2 | greedy | 2.50 MiB |
| 6 | 21 | 18 | 19 | 3 | 5 | 4 | lazy | 2.50 MiB |
| 7 | 21 | 19 | 20 | 4 | 5 | 8 | lazy | 5.00 MiB |
| 8 | 21 | 19 | 20 | 4 | 5 | 16 | lazy2 | 5.00 MiB |
| 9 | 22 | 20 | 21 | 4 | 5 | 16 | lazy2 | 10.00 MiB |
| 10 | 22 | 21 | 22 | 5 | 5 | 16 | lazy2 | 20.00 MiB |
| 11 | 22 | 21 | 22 | 6 | 5 | 16 | lazy2 | 20.00 MiB |
| 12 | 22 | 22 | 23 | 6 | 5 | 32 | lazy2 | 40.00 MiB |
| 13 | 22 | 22 | 22 | 4 | 5 | 32 | btlazy2 | 32.00 MiB |
| 14 | 22 | 22 | 23 | 5 | 5 | 32 | btlazy2 | 48.00 MiB |
| 15 | 22 | 23 | 23 | 6 | 5 | 32 | btlazy2 | 64.00 MiB |
| 16 | 22 | 22 | 22 | 5 | 5 | 48 | btopt | 32.14 MiB |
| 17 | 23 | 23 | 22 | 5 | 4 | 64 | btopt | 48.14 MiB |
| 18 | 23 | 23 | 22 | 6 | 3 | 64 | btultra | 48.64 MiB |
| 19 | 23 | 24 | 22 | 7 | 3 | 256 | btultra2 | 80.64 MiB |
| 20 | 25 | 25 | 23 | 7 | 3 | 256 | btultra2 | 160.64 MiB |
| 21 | 26 | 26 | 24 | 7 | 3 | 512 | btultra2 | 320.64 MiB |
| 22 | 27 | 27 | 25 | 9 | 3 | 999 | btultra2 | 640.64 MiB |

#### `srcSize <= 256 KB` (`clevels.h:52-77`)

| level | W | C | H | S | L | TL | strategy | finder tables |
|---:|---:|---:|---:|---:|---:|---:|---|---:|
| 1 | 18 | 13 | 14 | 1 | 6 | 0 | fast | 64 KiB |
| 2 | 18 | 14 | 14 | 1 | 5 | 0 | **dfast** | 128 KiB |
| 3 | 18 | 16 | 16 | 1 | 4 | 0 | dfast | 512 KiB |
| 4 | 18 | 16 | 17 | 3 | 5 | 2 | **greedy** | 640 KiB |
| 5 | 18 | 17 | 18 | 5 | 5 | 2 | greedy | 1.25 MiB |
| 6 | 18 | 18 | 19 | 3 | 5 | 4 | lazy | 2.50 MiB |
| 7 | 18 | 18 | 19 | 4 | 4 | 4 | lazy | 2.50 MiB |
| 8 | 18 | 18 | 19 | 4 | 4 | 8 | lazy2 | 2.50 MiB |
| 9 | 18 | 18 | 19 | 5 | 4 | 8 | lazy2 | 2.50 MiB |
| 10 | 18 | 18 | 19 | 6 | 4 | 8 | lazy2 | 2.50 MiB |
| 11 | 18 | 18 | 19 | 5 | 4 | 12 | btlazy2 | 3.00 MiB |
| 12 | 18 | 19 | 19 | 7 | 4 | 12 | btlazy2 | 4.00 MiB |
| 13 | 18 | 18 | 19 | 4 | 4 | 16 | btopt | 3.14 MiB |
| 14 | 18 | 18 | 19 | 4 | 3 | 32 | btopt | 3.64 MiB |
| 15 | 18 | 18 | 19 | 6 | 3 | 128 | btopt | 3.64 MiB |
| 16 | 18 | 19 | 19 | 6 | 3 | 128 | btultra | 4.64 MiB |
| 17 | 18 | 19 | 19 | 8 | 3 | 256 | btultra | 4.64 MiB |
| 18 | 18 | 19 | 19 | 6 | 3 | 128 | btultra2 | 4.64 MiB |
| 19 | 18 | 19 | 19 | 8 | 3 | 256 | btultra2 | 4.64 MiB |
| 20 | 18 | 19 | 19 | 10 | 3 | 512 | btultra2 | 4.64 MiB |
| 21 | 18 | 19 | 19 | 12 | 3 | 512 | btultra2 | 4.64 MiB |
| 22 | 18 | 19 | 19 | 13 | 3 | 999 | btultra2 | 4.64 MiB |

#### `srcSize <= 128 KB` (`clevels.h:78-103`)

| level | W | C | H | S | L | TL | strategy | finder tables |
|---:|---:|---:|---:|---:|---:|---:|---|---:|
| 1 | 17 | 12 | 13 | 1 | 6 | 0 | fast | 32 KiB |
| 2 | 17 | 13 | 15 | 1 | 5 | 0 | fast | 128 KiB |
| 3 | 17 | 15 | 16 | 2 | 5 | 0 | dfast | 384 KiB |
| 4 | 17 | 17 | 17 | 2 | 4 | 0 | dfast | 1.00 MiB |
| 5 | 17 | 16 | 17 | 3 | 4 | 2 | greedy | 640 KiB |
| 6 | 17 | 16 | 17 | 3 | 4 | 4 | lazy | 640 KiB |
| 7 | 17 | 16 | 17 | 3 | 4 | 8 | lazy2 | 640 KiB |
| 8 | 17 | 16 | 17 | 4 | 4 | 8 | lazy2 | 640 KiB |
| 9 | 17 | 16 | 17 | 5 | 4 | 8 | lazy2 | 640 KiB |
| 10 | 17 | 16 | 17 | 6 | 4 | 8 | lazy2 | 640 KiB |
| 11 | 17 | 17 | 17 | 5 | 4 | 8 | btlazy2 | 1.00 MiB |
| 12 | 17 | 18 | 17 | 7 | 4 | 12 | btlazy2 | 1.50 MiB |
| 13 | 17 | 18 | 17 | 3 | 4 | 12 | btopt | 1.64 MiB |
| 14 | 17 | 18 | 17 | 4 | 3 | 32 | btopt | 2.14 MiB |
| 15 | 17 | 18 | 17 | 6 | 3 | 256 | btopt | 2.14 MiB |
| 16 | 17 | 18 | 17 | 6 | 3 | 128 | btultra | 2.14 MiB |
| 17 | 17 | 18 | 17 | 8 | 3 | 256 | btultra | 2.14 MiB |
| 18 | 17 | 18 | 17 | 10 | 3 | 512 | btultra | 2.14 MiB |
| 19 | 17 | 18 | 17 | 5 | 3 | 256 | btultra2 | 2.14 MiB |
| 20 | 17 | 18 | 17 | 7 | 3 | 512 | btultra2 | 2.14 MiB |
| 21 | 17 | 18 | 17 | 9 | 3 | 512 | btultra2 | 2.14 MiB |
| 22 | 17 | 18 | 17 | 11 | 3 | 999 | btultra2 | 2.14 MiB |

#### `srcSize <= 16 KB` (`clevels.h:104-129`)

| level | W | C | H | S | L | TL | strategy | finder tables |
|---:|---:|---:|---:|---:|---:|---:|---|---:|
| 1 | 14 | 14 | 15 | 1 | 5 | 0 | fast | 128 KiB |
| 2 | 14 | 14 | 15 | 1 | 4 | 0 | fast | 128 KiB |
| 3 | 14 | 14 | 15 | 2 | 4 | 0 | dfast | 192 KiB |
| 4 | 14 | 14 | 14 | 4 | 4 | 2 | **greedy** | 128 KiB |
| 5 | 14 | 14 | 14 | 3 | 4 | 4 | lazy | 128 KiB |
| 6 | 14 | 14 | 14 | 4 | 4 | 8 | lazy2 | 128 KiB |
| 7 | 14 | 14 | 14 | 6 | 4 | 8 | lazy2 | 128 KiB |
| 8 | 14 | 14 | 14 | 8 | 4 | 8 | lazy2 | 128 KiB |
| 9 | 14 | 15 | 14 | 5 | 4 | 8 | btlazy2 | 192 KiB |
| 10 | 14 | 15 | 14 | 9 | 4 | 8 | btlazy2 | 192 KiB |
| 11 | 14 | 15 | 14 | 3 | 4 | 12 | btopt | 338 KiB |
| 12 | 14 | 15 | 14 | 4 | 3 | 24 | btopt | 402 KiB |
| 13 | 14 | 15 | 14 | 5 | 3 | 32 | btultra | 402 KiB |
| 14 | 14 | 15 | 15 | 6 | 3 | 64 | btultra | 466 KiB |
| 15 | 14 | 15 | 15 | 7 | 3 | 256 | btultra | 466 KiB |
| 16 | 14 | 15 | 15 | 5 | 3 | 48 | btultra2 | 466 KiB |
| 17 | 14 | 15 | 15 | 6 | 3 | 128 | btultra2 | 466 KiB |
| 18 | 14 | 15 | 15 | 7 | 3 | 256 | btultra2 | 466 KiB |
| 19 | 14 | 15 | 15 | 8 | 3 | 256 | btultra2 | 466 KiB |
| 20 | 14 | 15 | 15 | 8 | 3 | 512 | btultra2 | 466 KiB |
| 21 | 14 | 15 | 15 | 9 | 3 | 512 | btultra2 | 466 KiB |
| 22 | 14 | 15 | 15 | 10 | 3 | 999 | btultra2 | 466 KiB |

### 2.3 Strategy grid (so crossovers are not missed)

Cell = strategy required for that level in that source-size class:

| L | default (>256K) | <=256K | <=128K | <=16K |
|---:|---|---|---|---|
| 1 | fast | fast | fast | fast |
| 2 | fast | **dfast** | fast | fast |
| 3 | dfast | dfast | dfast | dfast |
| 4 | dfast | **greedy** | dfast | **greedy** |
| 5 | greedy | greedy | greedy | **lazy** |
| 6 | lazy | lazy | lazy | **lazy2** |
| 7 | lazy | lazy | **lazy2** | lazy2 |
| 8-10 | lazy2 | lazy2 | lazy2 | **btlazy2** (9-10) / lazy2 (8) |
| 11-12 | lazy2 | **btlazy2** | **btlazy2** | **btopt** |
| 13-15 | **btlazy2** | **btopt** | **btopt** | **btultra** |
| 16-17 | **btopt** | **btultra** | **btultra** | **btultra2** |
| 18 | **btultra** | **btultra2** (18-22) | **btultra** (18) / **btultra2** (19+) | **btultra2** |
| 19-22 | **btultra2** | btultra2 | btultra2 | btultra2 |

Consequences for slicing: level 4 already needs the greedy finder and the
row/chain matcher machinery; levels 5-10 need greedy/lazy/lazy2 and btlazy2
(9-10 in the 16 KiB class) but not the optimal parser; levels 11-12 need
`btopt` because the 16 KiB class reaches it; levels 13-15 need `btopt` and
`btultra` (16 KiB class) **and the post-sequence block splitter** because
the 128 KiB/256 KiB classes reach btopt with windowLog 17/18 ≥17; levels
16-19 need `btultra2` plus everything above.

### 2.4 Strategy-dependent switches (the complete list from the C source)

Every switch below is conditional on `cParams.strategy`, not on a level
number.  All level semantics follow from the row's strategy.

| Feature | Rule (C source) | Effect on levels |
|---|---|---|
| Row match finder auto | `ZSTD_rowMatchFinderSupported`: greedy..lazy2; auto enables iff `windowLog > 14` (`zstd_compress.c:225-245`). | Greedy/lazy/lazy2 classes with W17-22 use row hash table + tag table; the `<=16 KiB` class (W14) uses the hash-chain lazy finder. With a dictionary the CDict's resolved `useRowMatchFinder` overrides the frame's (see §5). |
| Pre-block splitter | `splitLevels[] = {0,0,1,2,2,3,3,4,4,4}` for strategies 1..9 (`zstd_compress.c:4555`), resolved as `ZSTD_splitBlock(level)`: level 0 → `fromBorders`; level 1..4 → `byChunks(level-1)` with records `(rate,hashLog)` = `(43,8),(11,9),(5,10),(1,10)` (`zstd_preSplit.c:154-188,228-238`). Gated by `srcSize >= 128KB`, `blockSizeMax >= 128KB`, `savings >= 3`. | fast→fromBorders; dfast→byChunks0; greedy/lazy→byChunks1; lazy2/btlazy2→byChunks2; btopt+→byChunks3. **The existing `split_compress.zig` only has byChunks0 (dfast); fromBorders and byChunks1/2/3 are all unported.** |
| Post-sequence block splitter | `ZSTD_resolveBlockSplitterMode`: strategy ≥btopt **and** effective `windowLog >= 17` (`zstd_compress.c:248-252,6377-6379`). | Levels with btopt/btultra/btultra2 and effective W≥17: default class from level 16 (that class only holds sources >256 KiB, so W≥19), 128 KiB/256 KiB classes from level 13 when effective W≥17 (sources >64 KiB), 16 KiB class never (W14). Emits multiple blocks per parser block; needs `ZSTD_compressBlock_splitBlock` and the estimator. |
| Literal compression floor | `ZSTD_minLiteralsToCompress`: `8 << min(9-strategy,3)` (6 when prev tree `valid`) (`zstd_compress_literals.c:109-127`). | 64 for fast..btlazy2 (strategy 1-6); 32 at btopt (7); 16 at btultra (8); 8 at btultra2 (9). |
| `preferRepeat` literal shortcut | `strategy < ZSTD_lazy && srcSize <= 1024` sets `HUF_flags_preferRepeat` (`zstd_compress_literals.c:162-167`). | On for fast/dfast/greedy (strategy 1-3), off for lazy(4) and above (and for lazy at level 5 in the 16 KiB class). |
| HUF optimal-depth search | `HUF_flags_optimalDepth` when strategy ≥`HUF_OPTIMAL_DEPTH_THRESHOLD` = ZSTD_btultra (8) (`lib/common/huf.h:117`, `huf_compress.c:1272-1327`). | On for btultra/btultra2 levels; `HUF_optimalTableLog` probes every table log from cardinality minimum to the 11-bit cap and picks the smallest estimated size, instead of the FSE heuristic. |
| Literal/block minGain | `ZSTD_minGain`: `(srcSize >> minlog) + 2`, `minlog = (strategy >= btultra) ? strategy-1 : 6` (`zstd_compress_internal.h:673-683`). | Shift 6 for strategy 1-7; shift 7 for btultra (8); shift 8 for btultra2 (9). Used by both `literals_compress` and the block entropy gate (`block_compress.zig:556,563`). |
| Sequence mode selection | `strategy < ZSTD_lazy` (fast, dfast, greedy) uses the heuristic with `mult = 10 - strategy` (`zstd_compress_sequences.c:157-235`); `strategy >= ZSTD_lazy` (lazy and above) uses integer cost comparison `ZSTD_crossEntropyCost`, `ZSTD_fseBitCost`, `ZSTD_NCountCost`, `ZSTD_entropyCost`, table `kInverseProbabilityLog256[256]`. | greedy levels use heuristic mult 7 (offset `dynamic_min` 28, lengths 56 for defaultNormLog 5/6); lazy and above use the cost model. `sequences_compress.zig:460-490` currently hardcodes the fast mult 9 and only the heuristic. |
| Literal compression disabled | `ZSTD_literalsCompressionIsDisabled`: only `strategy == ZSTD_fast && targetLength > 0` (negative levels) (`zstd_compress_internal.h:685-698`). | No effect on positive levels 1-19 (all fast rows have TL 0). |
| Long-distance matching auto | `ZSTD_resolveEnableLdm`: strategy ≥btopt **and** `windowLog >= 27` (`zstd_compress.c:269-273`). | Level 22 default row W27 on source >64 MiB file form, and **any** pipe/unknown-size input at level 22 (unknown source keeps row W27). Levels 20-21 W25/26 and all levels ≤19 do not auto-enable LDM. Explicit `--long` is separate. |
| Chain-table allocation | `ZSTD_allocateChainTable`: false for fast and row-based greedy/lazy/lazy2; true for dfast, chain-based greedy/lazy/lazy2, btlazy2, btopt+ (`zstd_compress.c:255-263`). | Table memory model in §2.5. |
| Job size (CLI MT path) | `jobLog = min(30, max(20, windowLog+2))`, or with LDM `max(21, cycleLog(chainLog,strategy)+3)` (`zstdmt_compress.c:1184-1195`); only when pledged source >512 KiB (`zstd_compress.c:6396-6399`). | Default row unknown/file-large job sizes: L1 W19→2 MiB; L2 W20→4 MiB; L3-8 W21→8 MiB; L9-16 W22→16 MiB; L17-19 W23→32 MiB; L20 128 MiB; L21 256 MiB; L22 512 MiB (and LDM). Job size uses the *adjusted* window for a known file size. |

### 2.5 Finder table memory (bytes, worst-case row widths, no dictionary)

- fast: `4 * 2^H` (one u32 position table; chain not allocated).
- dfast: `4 * (2^H + 2^C)` (long hash table + small hash table, both u32;
  `ZSTD_allocateChainTable` returns true for dfast).
- greedy/lazy/lazy2 with row MF (W > 14): `4*2^H + 2^H = 5*2^H`
  (`hashTable` u32 entries + `tagTable` one byte per entry) plus 8-entry
  `hashCache` (32 B) and salt state.
- greedy/lazy/lazy2 with chain (W <= 14): `4 * (2^H + 2^C)`.
- btlazy2: `4 * (2^H + 2^C)` (`btLog = C - 1`, two u32 pointers per node =
  `2^C` u32).
- btopt/btultra/btultra2: `4 * (2^H + 2^C)` + `4 * 2^min(17, W)` when
  `minMatch == 3` (`hashTable3`, `ZSTD_HASHLOG3_MAX=17` at
  `zstd_compress.c:55-56,1999`) + `~149,072 B` opt state (`priceTable`
  4099 × 28 B, `matchTable` 4099 × 8 B, four freq tables `(256+36+53+32)*4`).
  `ZSTD_OPT_NUM = 4096`, `ZSTD_OPT_SIZE = 4099` (`lib/common/zstd_internal.h:62`,
  `zstd_compress_internal.h:226`).

The corresponding C one-shot estimates from `ZSTD_estimateCCtxSize` (runs
monotonically non-decreasing with level; includes block state, token space
and `tmpWorkspace`; measured by the C probe) are: L1 0.58 MB, L2 0.78 MB,
L3 1.30 MB, L4 2.61 MB, L5-6 3.66 MB, L7-8 6.81 MB, L9 13.10 MB,
L10-11 25.68 MB, L12-14 50.85 MB, L15-18 67.63 MB, L19 85.20 MB,
L20 169.08 MB, L21 336.86 MB, L22 739.59 MB.  The level-15 jump is btlazy2's 64 MiB chain table
and the level-19 jump is btultra2's C24 tree; L22's extra ~64 MB over the 640 MiB hash+chain is LDM
(`ldmEntry_t` 8 B × 2^23 plus bucket bytes and 48 KiB rawSeq storage).

For the streaming `Writer.Buffer(window_log)`, add the history and block
scratch to the finder tables: current `Buffer` layout adds
`history (1<<W) + block + literals(block) + target(block+3) + sequences`
(`src/zstd/Writer.zig:101-123`); at 128 KiB blocks the non-history fixed
scratch is about 0.9 MiB (block + literals + target + sequences), added to
history (`1<<W`) and finder tables.  Approximate default-row writer memory:
L2 ~2.2 MiB, L4 ~5 MiB, L5-6 ~5.4 MiB, L7-8 ~7.9 MiB,
L9 ~15 MiB, L10-11 ~25 MiB, L12 ~45 MiB, L13 ~37 MiB, L14 ~53 MiB,
L15 ~69 MiB, L16 ~37 MiB, L17-18 ~57 MiB, L19 ~90 MiB, L20 ~194 MiB,
L21 ~386 MiB, L22 ~834 MiB (incl. LDM).  These exceed the current
fixed 1.375 MiB `encode.Buffer` and 2.2/3.6 MiB `Writer.Buffer` sizes by
large factors; the parent API decision in §9 is not optional for any level
≥5.

### 2.6 What the landed levels 1 and 3 already implement

- **Parameters**: `match_compress.Params` carries only
  `level, window_log, hash_log, chain_log, mls` (`match_compress.zig:83-138`);
  `classRow` has only levels 1 and 3 rows (`match_compress.zig:154-181`).
  `forSource` implements the table-select + adjust order for those rows;
  `nextPow2Log` floor 6; `dictParams`/`forSourceAttached`/`forSourceCopied`/
  `forStreaming` cover the dictionary/streaming shapes (`:410-523`).
  `DictParams`/fast capacities: fast dict table cap `1<<15`
  (`match_compress.zig:389`), dfast long/small caps `1<<17`/`1<<16`
  (`dfast_compress.zig:82-86`).
- **Finders**: fast noDict/attach/extDict (mls 5-7 only,
  `match_compress.zig:332-335,798,1045`); dfast noDict/attach/extDict
  (mls 4-7, `dfast_compress.zig:412-417,689,1036`); short-cache tagged CDict
  fills and copy with tag stripping; index-overlap checks; repcode pre-check
  and offset-2 chain.
- **Emission**: raw/RLE/compressed ladder with minGain shift 6; literals
  fast ladder (floor 64, preferRepeat on, no optimalDepth, minGain 6);
  sequences fast heuristic with mult 9 and nbSeq≤2 Predefined preference;
  first-block RLE suppression; per-block offcode repeat demotion.
- **Splitter**: `split_compress.zig` implements only `byChunks0` (rate 43,
  hashLog 8) and dispatches it for level 3; level 1 returns full blocks
  (TE8 documented: missing `fromBorders`).  Both `fromBorders` and
  `byChunks1/2/3` are absent.
- **Dictionaries**: `Dictionary.zig` parse-once value with the level-1 fast
  CDict table and level-3 dfast CDict tables (`@sizeOf(Dictionary)=947,824`
  pinned at `Dictionary.zig:497`), attach/copy cutoffs 8 KiB/16 KiB
  (`match_compress.zig:499-508`), `ZSTD_loadCEntropy` promotion rules in
  the entropy state.
- **Buffers/stack**: `encode.Buffer` 4 arrays (128K literals + 512K seqs +
  512K long + 256K small = 1.375 MiB), `compress` stack-allocates it;
  `Writer.Buffer(window_log)` sizes tables to level-3 dictionary maxima
  (17/16); `Reader` default window 8 MiB.

## 3. Range-by-range requirements

### 3.0 Modules by range (what to add or change in this tree)

| Range | Modules/files | Principal changes |
|---:|---|---|
| 2 | `match_compress.zig` (Params/classRow/adjust, fast mls4, fast dict cap), `dfast_compress.zig` (param rows), `block_compress.zig` (dispatch), `split_compress.zig` (`fromBorders`), `encode.zig`, `Writer.zig`, `Dictionary.zig` (`matchParams`), tests/`golden.zig` | full 4×22 cparams table + strategy/S/TL; fast hash width 4; fast CDict table cap H16; fromBorders splitter; level-2 parity |
| 4 | new `lazy_compress.zig` (or extended `match_compress.zig`: HC/row search + greedy lazy-generic depth 0), `dfast_compress.zig` table caps H18/C18, `Dictionary.zig` CDict capacities, `split_compress.zig` (`byChunks1`), `sequences_compress.zig` (heuristic mult by strategy), `block_compress.zig`, `encode.zig`, `Writer.zig` | greedy finder for the 256K/16K classes; widened dfast tables; byChunks1; strategy-aware heuristic; DDS contract for greedy dictionaries (S3) |
| 5-10 | lazy module depths 1/2 + row hash table/tag/cache/salt + extDict/DMS/DDS variants; `btlazy2` DUBT + `reduceTable_btlazy2`; `sequences_compress.zig` cost model; `literals_compress.zig` preferRepeat strategy gate; `split_compress.zig` (`byChunks2`); `block_compress.zig`; `encode.zig`/`Writer.zig` buffers | greedy/lazy/lazy2 + btlazy2; sequence cost model; splitters; row salt; dictionary DDS/row/bt paths; memory sizing |
| 11-12 | new `opt_compress.zig` (price model, BT/HC3, opt tables, BT match list), `split_compress.zig` (`byChunks3`), `block_compress.zig` dispatch, `sequences_compress.zig`/dictionary symbolCost seeding, `encode.zig`/`Writer.zig` buffers | optimal parser optLevel 0 (`btopt`) for 16K class; btlazy2 in 128/256K classes already present; ~149 KiB opt state; Level 12 40 MiB tables |
| 13-15 | new post-splitter module (or `block_compress.zig` refactor: estimator, `deriveBlockSplits`, partition emission, offcode reconciliation); `opt_compress.zig` optLevel 2 (`btultra`); `huff0_compress.zig` (`HUF_optimalTableLog` optimal depth); `literals_compress.zig` (floor 16, minGain 7); `block_compress.zig` (minGain shift, multi-block write); `Dictionary.zig` seeding | post-sequence splitter for btopt/btultra W≥17; btultra; HUF optimal-depth; rep reconciliation; multi-block checksum/emission |
| 16-19 | `opt_compress.zig` (`btultra2` two-pass first block; dict mode maps to btultra), `block_compress.zig`/splitter default, `huff0_compress.zig`/`literals_compress.zig` (floor 8, minGain 8), buffers | btultra2 plus default-class post-splitter; 80 MiB tables; Reader default window boundary at W23 |
| 20-22 | new `ldm_compress.zig` (gear hash/rolling sequences, LDM params), huge allocation paths, oracle `--ultra`; `Reader` window documentation | LDM auto at W27/level 22 (pipe or >64 MiB file), 160-640 MiB tables + 64 MiB LDM, W25-27 >8 MiB; **recommend leaving `error.Unimplemented`** |


### 3.1 Level 2

- **Rows**: default fast `(20,15,16,1,6,0)`, `<=128K` fast
  `(17,13,15,1,5,0)`, `<=16K` fast `(14,14,15,1,4,0)`, `<=256K` **dfast**
  `(18,14,14,1,5,0)`.  No targetLength effect (all 0).
- **Needs**:
  - Full 4-table `Params` + strategy field + adjust extensions (searchLog,
    targetLength; cycleLog only matters once btlazy2 appears, but the table
    code is one change).
  - Fast finder: add `mls=4` to the three dispatch switches and `hashAt`
    (prime4 already exists; `hashAtWidth` already supports 4).  The C
    fast wrapper has cases 4-7 for noDict/dictMatchState/extDict
    (`zstd_fast.c:425-470,681-684,962-965`), and `targetLength=0` keeps the
    existing noDict stepSize 2 / attach stepSize 1.
  - Dfast finder: existing scans already support the `<=256K` row
    (H14/C14/L5); only table capacity and params dispatch change.
  - Splitter: fast rows resolve to `fromBorders` (unported).  For exact
    level-2 parity, port `ZSTD_splitBlock_fromBorders`
    (`zstd_preSplit.c:189-226`); this also closes level 1's documented TE8
    gap on split-triggering inputs (mixed/RFC7932 classes).
  - Dictionaries: level 2 fast CDict widths can reach H16 (default-row
    dictionary class) vs the current `1<<15` cap; extend the fast dict table
    appropriately.  Level 2 dfast dict tables fit current dfast capacities: level 2's
    default-row strategy is fast, so dfast exists only in the `<=256K`
    row, whose dictionary rSize is at most 256 KB → H14/C14; safe.  No DDS
    (fast/dfast unsupported by `ZSTD_dedicatedDictSearch_isSupported`).
  - Splitter/frame/job: default W20 → job size 4 MiB (`1<<(20+2)`), so
    parity sweep can go up to 4 MiB; the existing 512 KiB MT threshold and
    512 KiB job chunking model (`encode.zig:239-246`) carry over.
- **Parity risk**: low-to-moderate.  Main traps: missing mls4 fast scan,
  `fromBorders` splitter, fast dict table cap, and job-size boundary in
  oracle scoping.  No strategy-dependent emission change (strategy 1 stays
  on the fast heuristic).  klauspost maps level 2 to its `SpeedFastest`
  encoder (different class; not a byte comparator).

### 3.2 Level 4

- **Rows**: default dfast `(21,18,18,1,5,0)`, `<=128K` dfast
  `(17,17,17,2,4,0)`, `<=256K` **greedy** `(18,16,17,3,5,2)`, `<=16K`
  **greedy** `(14,14,14,4,4,2)`.
- **Needs**:
  - Dfast widths: default H18/C18 = 2 MiB tables, `<=128K` H17/C17 =
    1 MiB.  Current caps H17/C16 are too small; `encode.Buffer` (long table
    512 KiB, small 256 KiB), `Writer` table slots, `dfast_compress.DictTables`
    capacities must grow to `1<<18` entries each.
  - **Greedy finder** = `ZSTD_compressBlock_lazy_generic` depth 0
    (`zstd_lazy.c:1516-1780`).  Required pieces: hash-chain search
    (`ZSTD_HcFindBestMatch`, strings at `:667-777`) for the W14 class and
    row search (`ZSTD_RowFindBestMatch`, `:1141-1320`) for the `<=256K`
    class (W18 > 14).  Both need the rep pre-check at `ip+1` (not the fast
    finder's +2), the `matchLength<4` skip step
    `((ip-anchor)>>8)+1` with `lazySkipping` at step>8, the
    gain comparisons (`ml*4 - highbit` in the depth-0 selection), backward
    extension after selection, immediate repchain at offset_2, and the
    noDict/extDict/DMS/DDS variants.  The row finder additionally needs the
    5·2^H byte layout, circular row insertion (1..rowMask, head at tag 0),
    tag-mask rotation/order, 8-entry hash cache, `nextToUpdate` skipping
    (96/32 positions around long matches), and the hash salt (§4.3).
  - Strategy plumbing in emission: greedy has strategy 3; literals floor
    still 64, minGain still shift 6, preferRepeat still on, HUF
    optimalDepth off; **sequences heuristic uses `mult = 10 - 3 = 7`**
    (offset threshold 28 vs 36 at fast), so `sequences_compress.selectMode`
    must take the strategy instead of hardcoding 9.
  - Pre-splitter: dfast rows → `byChunks0` (already ported); greedy rows →
    `byChunks1` (rate 11, hashLog 9, 2-byte KNUTH hash).  Source gating
    splits only full 128 KiB blocks after the first block's savings; in the
    `<=256K` class, greedy level 4 therefore only offers a full second block
    at exactly 262,144 bytes (a 128-256 KiB source has a shorter second
    block and never splits), so include a 256 KiB parity row.  The 16 KiB
    class's blockSizeMax is 16 KiB (<128 KiB) and never reaches the
    splitter.
  - Dictionaries: dfast rows reuse the existing tagged attach/copy CDict
    machinery once capacities widen; **greedy rows are where DDS arrives**:
    the CLI sets `ZSTD_c_enableDedicatedDictSearch=1` unconditionally
    (`programs/fileio.c:1181`), and greedy is supported (CCtx created with
    `hashLog+2` buckets), so a level-4 dictionary frame with source ≤256 KiB
    uses the DDS CDict layout, `ZSTD_dedicatedDictSearch_lazy_loadDictionary`
    and `_lazy_search`, and always attaches (`ZSTD_shouldAttachDict` returns
    true for DDS, `zstd_compress.c:2314-2322`).  Dfast dictionary rows
    (source >256 KiB, or dfast classes) do not use DDS.
- **Parity risk**: moderate/high for the greedy rows (new finder + row salt
  + DDS+CDict layout), low for dfast parameter rows.  Buffer growth to
  2 MiB tables + sequence/block scratch exceeds the current 1.375 MiB
  `encode.Buffer` and makes stack `compress` untenable.

### 3.3 Levels 5-10 (and the 11-12 crossovers)

- **Strategies**: 5 greedy (default/≤256/≤128) or lazy (≤16K); 6-7 lazy
  (plus lazy2 in ≤16K at 6 and ≤128K at 7); 8-10 lazy2 except btlazy2 at
  9-10 in ≤16K.
- **Finder work**:
  - `ZSTD_compressBlock_lazy_generic` depths 0/1/2 for greedy/lazy/lazy2
    (`zstd_lazy.c:1784-1914`), both `search_hashChain` and `search_rowHash`,
    all four dict modes (`noDict`, `extDict`, `dictMatchState`,
    `dedicatedDictSearch`) and their row variants; `ZSTD_compressBlock_lazy_extDict_generic`
    (`:1937-2140`) for the copy path.  The lazy depth-1/2 loops add the
    second/third position gain comparisons and rep checks at ip; backward
    extension and rep history must match exactly.
  - Row matcher details: `rowLog = clamp(searchLog,4,6)`; `rowHashLog = H -
    rowLog` (`zstd_compress.c:2047-2049`); table entries are `(tag,row head,
    position)` as above; search hashes `rowHashLog+8` bits with
    `ZSTD_hashPtrSalted(ip, rowHashLog+8, mls, hashSalt)` (the high
    `rowHashLog` bits pick the row, the low 8 the tag), where `mls` is
    clamped to 4..6 for lazy strategies
    (`zstd_lazy.c:1522-1524`); `hashSalt` advances only on context reset
    (`ZSTD_advanceHashSalt`, `zstd_compress.c:1979-1981,2039-2040`), starts
    zero on a fresh CCtx, and a fresh frame's first reset therefore uses
    `bitmix(0,8) ^ bitmix(0,4) = 0x835892b4bb2cae74` (computed from the
    function in `zstd_compress.c:1971-1978`); CDict tables use salt 0
    (`:2044`) and the copy path copies that 0 (`:2453`).  The DDS/row and
    chain lazySkipping paths must be bit-identical in candidate order and
    stop conditions; SWAR/SIMD match-mask bit order is observable.
  - `btlazy2` (`zstd_lazy.c:27-409,1916-1933,2192-2199`): binary tree DUBT
    with unsorted-mark chain, `ZSTD_updateDUBT`, `ZSTD_insertDUBT1`,
    `ZSTD_DUBT_findBestMatch`, `ZSTD_DUBT_findBetterDictMatch`, tree update
    skip (`nextToUpdate`); needs hash + chain tables, `searchLog` as
    `1<<searchLog` compares, minMatch clamped 4..6, and
    `ZSTD_reduceTable_btlazy2` preserving unsorted-marker value 1 on index
    overflow/window rebase (`zstd_compress.c:2659-2677,4526-4541`).  No row
    finder and no DDS for btlazy2 (CDict normal table filled by
    `ZSTD_updateTree`, `zstd_compress.c:5006-5035`).
- **Emission work**:
  - **Sequences cost model** for strategy ≥lazy (lazy=4, lazy2=5, btlazy2=6,
    and btopt+): port `kInverseProbabilityLog256[256]`,
    `ZSTD_crossEntropyCost`, `ZSTD_fseBitCost`, `ZSTD_NCountCost`,
    `ZSTD_entropyCost` and `ZSTD_selectEncodingType`'s branch
    (`zstd_compress_sequences.c:21-235`).  Our `sequences_compress.write`
    currently computes `selectMode` from the fast heuristic at the top of the
    section; it will need the strategy, the previous table's encoded cost
    (the `FSE_CTable` symbolTT / `FSE_bitCost` equivalent), and the default
    norm cost.  Repeat mode is considered even when `nbSeq >= 1000` under
    the cost model; table modes still must respect `default_allowed`.
  - Literals: `preferRepeat` off for strategy ≥lazy; `minLiteralsToCompress`
    still 64 through btlazy2; minGain still 6; HUF optimalDepth still off.
    `literals_compress.write` needs strategy threading for the first two
    and future levels.
  - Block minGain stays `(size>>6)+2`.
  - Pre-splitter: greedy/lazy → byChunks1; lazy2/btlazy2 → byChunks2
    (rate 5, hashLog 10).  Both must be parameterized in `split_compress`
    (hash2 with `MEM_read16(p) * 0x9e3779b9 >> (32-hashLog)` for
    hashLog > 8, `zstd_preSplit.c:30-39,154-188`).  Post-sequence splitter
    stays off: levels 5-10 contain no btopt, and the only btopt rows
    (11-12 in the 16 KiB class) have W14 < 17.
  - `block_compress.writeEntropy` / `writeBlock` need strategy parameter and
    new finder dispatch; the post-splitter path is not needed until 11-12
    in the 16 KiB class (W14 disables post; so none here).
- **Tables/buffers**: default row 2.5 MiB (5-6), 5 MiB (7-8), 10 MiB (9),
  20 MiB (10); `Writer` with W21/22 needs 5-25 MiB; `encode.Buffer` must
  become level-aware or caller/allocator-owned.  max window W22 (4 MiB)
  for levels 9+; all within Reader's 8 MiB default.
- **Dictionary implications**:
  - Greedy/lazy/lazy2 use DDS under the CLI for every size class (the
    `hashLog+2` CDict params; for the 16 KiB class the row is H14=C14, but
    DDS adds 2 to H before support check, so H16>C14 is supported).  The
    CDict layout uses hashTable `2^(H+2)` u32 + chainTable `2^C` u32 +
    tagTable if row enabled at CDict creation (dict window >14; e.g. a
    110 KiB dict gives W17 → row enabled; a 4-14 KiB dict gives W14 →
    row disabled).  DDS attaches for every source size (never copies).
    Level 5-12 CDict memory is about 11-176 MiB.  The current single-value
    `Dictionary` cannot carry these tables; do not stuff them into the
    parser value.
  - btlazy2 dictionaries are normal CDict (no DDS); attach cutoff 32 KiB
    (`attachDictSizeCutoffs[btlazy2]=32KB`, `zstd_compress.c:2295-2307`),
    normal `shouldAttachDict`; `ZSTD_loadDictionaryContent` fills a full
    sorted tree via `ZSTD_updateTree`; attach/copy logic as existing.
- **Parity risk**: high (row finder salt/candidate order; lazySkipping;
  cost-model integer exactness; DDS; splitters; dictionary memory).  No
  post-splitter here is a relief.  This is the largest "finder/emission"
  slice and should be split into 5-10 then 11-12.

### 3.4 Levels 11-12

- **Strategies**: default lazy2 (already from 5-10); `<=256K` and `<=128K`
  btlazy2 (already from 9-10 for W14; same tree on larger tables); `<=16K`
  **btopt** (new optimal parser in a W14 class).
- **Optimal parser (`zstd_opt.c`)**:
  - Block compressor `ZSTD_compressBlock_opt_generic` (`:1077-1450`) with
    `optLevel` 0 for btopt (`ZSTD_compressBlock_opt0`), 2 for
    btultra/btultra2; `minMatch = (cParams->minMatch==3)?3:4`;
    `sufficient_len = min(targetLength, 4095)`.
  - Price model: `ZSTD_bitWeight` / `ZSTD_fracWeight`, `kAccuracyLog`/
    `BITCOST_MULTIPLIER` (8-bit fixed point; `WEIGHT(stat,opt)` uses bit
    weights at optLevel 0 and fractional at optLevel 2), `ZSTD_setBasePrices`,
    `ZSTD_rescaleFreqs` (initialises from source histogram, or from
    dictionary symbol costs when `symbolCosts->huf.repeatMode == valid`,
    else predef stats for srcSize≤8, and downscales prior block stats),
    `ZSTD_rawLiteralsCost`, `ZSTD_litLengthPrice`, `ZSTD_getMatchPrice`
    (optLevel<2 adds a long-offset handicap for offCode≥20; always adds
    `BITCOST_MULTIPLIER/5` to discourage extra sequences),
    `ZSTD_updateStats` (literal frequency +2 scaling).  `ZSTD_rescaleFreqs`
    must seed from `Dictionary` entropy tables on the dictionary path.
  - Match candidate collection: binary tree `ZSTD_insertBt1` /
    `ZSTD_updateTree_internal` / `ZSTD_insertBtAndGetAllMatches` with
    `ZSTD_OPT_NUM`/match table; repcode candidates at `ll0`; HC3 hash table
    for `mls==3` (`ZSTD_insertAndFindFirstIndexHash3`, `hashTable3`,
    `ZSTD_hash3Ptr`), and noDict/extDict/dictMatchState modes; `optLdm`
    hooks are stubs unless LDM.
  - Tables: H/C (and H3 when L=3) + opt state ~149 KiB; the `priceTable`
    and `matchTable` must live in caller scratch (`encode.Buffer` or
    allocator); 16 KiB class uses W14/H14/C15 → tables small.
  - `btopt` with dictionary: `ZSTD_compressBlock_btopt_dictMatchState` and
    `_extDict` exist; attach cutoff 32 KiB; normal CDict tables; no DDS.
- **Emission**: strategy 7 → minGain shift 6, literals floor 32,
  HUF optimalDepth still off, sequences cost model already from 5-10; no
  post-sequence splitter (W14 disables it); pre-splitter for btopt+ is
  byChunks3 but cannot fire (blockSizeMax 16 KiB <128 KiB).  Levels 11-12
  in the larger classes stay on their existing lazy2/btlazy2 paths.
- **Tables/buffers**: default lazy2 20/40 MiB (11/12), `<=256K` btlazy2
  3/4 MiB, `<=128K` 1/1.5 MiB, `<=16K` btopt 0.33/0.4 MiB.  Level 12
  default 40 MiB is the worst row in the 1-12 range.
- **Parity risk**: high for the optimal parser (price integer math, stats
  scaling, HC3, dictionary seeded stats, tie behavior) and moderate for
  11-12 btlazy2 (already built for 9-10).  Parity is reachable because the
  parser is deterministic closed-form C, but every constant matters.

### 3.5 Levels 13-15

- **Strategies**: default btlazy2 (already in 9-10/11-12); `<=256K`/`<=128K`
  btopt (needs post-sequence splitter for effective W≥17: sources >64 KiB
  in those classes, e.g. 70-256 KiB); `<=16K` btultra (optLevel 2, plus
  HUF optimalDepth + literals floor 16 + minGain shift 7, all with W14 so
  no post splitter).
- **New pieces**:
  - `btultra` = `ZSTD_compressBlock_opt2` (optLevel 2) with no two-pass
    first block; optLevel 2 changes `WEIGHT` to `ZSTD_fracWeight`, drops
    the long-offset handicap, and enables the extra literal-lookahead
    check in the literal relaxation path (`optLevel>=1`, `zstd_opt.c:1300+`).
  - **Post-sequence block splitter** for strategy ≥btopt && W≥17:
    `ZSTD_compressBlock_splitBlock` (`zstd_compress.c:4255-4354`) calls
    `ZSTD_deriveBlockSplits` (`:4197-4253`): recursively bisects the
    sequence list at `mid = (start+end)/2` while
    `end-start >= MIN_SEQUENCES_BLOCK_SPLITTING (300)` and
    `splits->idx < 196`; estimates each chunk with
    `ZSTD_buildEntropyStatisticsAndEstimateSubBlockSize` (`:3948-3999`) and
    `ZSTD_estimateBlockSize_literal`/`_sequences`
    (`zstd_compress_superblock.c`), splitting only if
    `firstHalf + secondHalf < original`.  It then emits each partition via
    `ZSTD_compressSeqStore_singleBlock` (`:4099-4190`) with `isPartition=1`,
    which runs `ZSTD_seqStore_resolveOffCodes` (`:4070-4097`) to reconcile
    compression/decompression repcode histories across raw/RLE/compressed
    partitions, and preserves the first-block RLE suppression and offcode
    repeat demotion rules.  It must emit real block headers and fold the
    checksum over each partition; the current `writeBlock` -> one-block
    assumption must be refactored (or splitter wrapped above it).
  - HUF optimal-depth search (`HUF_flags_optimalDepth`,
    `HUF_OPTIMAL_DEPTH_THRESHOLD=ZSTD_btultra`) and `ZSTD_minGain` shift
    7; literals floor 16; `preferRepeat` already off.
- **Post splitter evidence**: C probe at 100 KiB/70 KiB RFC-8878 text:
  levels 13-19 `auto == forced enable != forced disable`
  (`POST 100K L13 auto=23512 dis=23504 en=23512`, etc); at 40 KiB level
  14/15 `auto == disable` (W16 <17); level 12 (btlazy2 in the 128K class)
  `auto == disable` even at 70/100 KiB.  This confirms both the
  strategy-and-W gate and that the post splitter changes bytes on ordinary
  ≤256 KiB inputs at levels 13-15 and not just at 16+.
- **Tables/buffers**: default btlazy2 32/48/64 MiB; `<=256K` btopt 3-4 MiB;
  `<=128K` btopt 1.6-2.1 MiB; `<=16K` btultra 0.4-0.5 MiB.  Writer
  default windows W22 (4 MiB history) for 13-15; buffers ~37-69 MiB at
  default row.
- **Dictionary implications**: btlazy2 attach cutoff 32 KiB; btopt cutoff
  32 KiB; btultra cutoff 8 KiB; all normal CDict tables (no DDS), attach or
  copy per `shouldAttachDict` (plus `ZSTD_USE_CDICT_PARAMS_SRCSIZE_CUTOFF`
  128 KiB / dict×6 rules; CLI local CDict has `compressionLevel=0` so it
  always enters `resetCCtx_usingCDict`, `zstd_compress.c:5238-5261`).
  `ZSTD_DUBT_findBetterDictMatch` and `ZSTD_insertBtAndGetAllMatches`'s
  `dictMatchState` branches needed; opt parser's `symbolCosts` seeding from
  the dictionary entropy tables needed for parity.  Dictionary match tables
  for bt strategies are 32-64 MiB at default; building per encode in a
  caller buffer is the realistic route.
- **Parity risk**: very high: post-splitter estimator must reproduce
  entropy metadata/costs exactly (including Huffman table build/tie-order
  sensitivity), partition recursion, repcode resolution, multi-block
  checksum/emission; optLevel2 price math; HUF optimalDepth.  Do not land
  13-15 partially without post-splitter parity on the ≤256K/≤128K classes.

### 3.6 Levels 16-19

- **Strategies**: default btopt (16-17), btultra (18), btultra2 (19);
  `<=256K` btultra (16-17), btultra2 (18+); `<=128K` btultra (16-18),
  btultra2 (19+); `<=16K` btultra2 (16+).
- **New pieces**:
  - `btultra2` (`zstd_opt.c:1517-1545`): same `opt2` parser on subsequent
    blocks, plus on the **first block only** if
    `litLengthSum==0`, no LDM sequences, no dictionary (`dictLimit ==
    lowLimit`), at frame start, and `srcSize > ZSTD_PREDEF_THRESHOLD (8)`,
    runs `ZSTD_initStats_ultra` (`:1484-1508`): a first `opt2` pass to seed
    `ms->opt` stats, then resets the seqStore/window positions and reruns
    `opt2` on the block with those stats.  Under a dictionary, btultra2 has
    no dictMatchState/extDict variant: `ZSTD_selectBlockCompressor` maps
    btultra2 to `btultra` for both dict modes (`zstd_compress.c:3069-3110`),
    and no two-pass path runs (guards fail); parity must match that mapping.
  - Post-sequences splitter on in the default class from 16 (that class is
    sources >256 KiB, effective W≥19), and in the 128/256 KiB classes from
    level 13 when effective W≥17 (sources >64 KiB); never in the 16 KiB
    class (W14); HUF optimalDepth + literals floor 8 + minGain shift 8
    for btultra2 rows.
  - Default-row `btultra2` at level 18 has L3 (hash3 table 0.5 MiB);
    level 17 btopt L4 has no H3.  Tables up to 48-80 MiB.
- **Tables/buffers**: default 32/48/48/80 MiB (16-19); `<=256K` 4.6 MiB;
  `<=128K` 2.1 MiB; `<=16K` 0.47 MiB.  Default Writer windows W22/W23
  (4/8 MiB history); level 19 default window W23 = 8 MiB, exactly the
  `Reader` default window and the RFC's 8 MB recommendation.  Buffer
  ~37-90 MiB at default row.
- **Parity risk**: high but bounded to btultra2's two-pass first block and
  the btultra/btopt paths already built for 13-15; the post-splitter and
  price model are the dominant risks.  Memory/API is the gating decision.

### 3.7 Levels 20-22 (`--ultra`)

- **CLI gate**: the CLI clamps levels above 19 to 19 unless `--ultra`
  (`programs/zstdcli.c:43,1525-1532`); its usage says "`-#` between 1 and
  19".  A byte pin at 20-22 must invoke `zstd --ultra -N`.
- **Rows**: default btultra2 W25/W26/W27, C25/C26/C27, H23/H24/H25,
  S7/S7/S9, TL256/512/999; other classes are W18/W17/W14 with searchLog
  10-13 and heavy btultra2.  Tables 160.6 / 320.6 / 640.6 MiB at default.
- **LDM**: `ZSTD_resolveEnableLdm` auto-enables when strategy ≥btopt and
  `windowLog >= 27` (`zstd_compress.c:269-273,6377-6379`).  For file input
  this requires source >64 MiB (adjust window reaches 27 only then); for
  pipe/unknown input at level 22 the default row W27 is retained, so LDM
  auto-enables on **any** pipe input (even tiny); this is a concrete
  file-vs-pipe class difference.  LDM parameters (`zstd_ldm.c:135-166`):
  `hashRateLog = 7 - strategy/3` = 4 for btultra2; `hashLog = clamp(windowLog
  - hashRateLog, 6..30)` = 23; `bucketSizeLog = clamp(strategy,4,9)` = 9;
  `minMatchLength = 64/2 = 32` for strategy ≥btultra.  Tables: 2^23 ×
  `ldmEntry_t` (8 B) = 64 MiB + 2^(23-9) bucket bytes = 16 KiB + rawSeq
  storage ~48 KiB; LDM gear table (`tests` 256 u64) and rolling-hash split
  logic (`ZSTD_ldm_gear_feed`, `ZSTD_ldm_generateSequences`,
  `ZSTD_ldm_blockCompress`) need porting, including job overlap/jobLog
  changes (`ZSTDMT_computeTargetJobLog` LDM formula -> jobLog 29 = 512 MiB).
- **Parity risk**: LDM + giant table memory + `--ultra` oracle scope +
  `Reader` default 8 MiB cannot decode W25-27 frames (its `WindowTooLarge`
  is correct; a caller could size a bigger Buffer, but the default refuses).
  Recommended: leave 20-22 `error.Unimplemented`; if implemented later it
  is its own project (LDM module + allocation API + oracle changes).

## 4. Byte-parity feasibility and target set

### 4.1 The house pin, restated for new levels

The existing pin (`src/zstd/README.md`, `src/zstd/AGENTS.md`): one-shot
`encode.compress` is byte-identical to the pinned CLI v1.5.7's **file
form** (exact Frame_Content_Size) when the source is at or below the
level's MT job size and `K` threads default has no job-boundary effects;
`Writer` is byte-identical to the CLI pipe form only at level 1, and is
round-trip-class (not byte-pinned) at level 3.  For new levels the same
scope is achievable and should be stated per level:

- CLI v1.5.7, file form, default threading, inputs at or below the level's
  job size (compute from adjusted windowLog, formula in §2.4/§4.2);
  above job size → round-trip only (CLI splits jobs; overlap/prefix and
  block boundaries differ).
- TE8 caveat: while `fromBorders` is unported, level 1 and **level 2 fast
  rows** have split-triggering parity holes (mixed/RFC7932-class inputs);
  porting `fromBorders` in the level-2 slice fixes both.  Greedy/lazy use
  `byChunks1`, not `fromBorders` (correcting a prior note's statement that
  greedy shared fromBorders; verified from `splitLevels[]` and probe 5:
  auto level 5 matched forced byChunks1 and differed from fromBorders).
- `Writer`: keep level 1 pipe byte pin; for levels ≥2, pin the streaming
  class (window/params via `forStreaming`) and round-trip through all
  decoders; do not claim CLI pipe byte parity (unknown-size CLI goes through
  the MT path with its own chunking and, at level 22, LDM).
- Dictionary pins: CLI `-D dict -level` file form (and pipe for level 1 as
  today); DDS parity is mandatory for greedy..lazy2 dictionary frames
  because the CLI enables it; do not claim dictionary parity at a level
  whose DDS/CDict path is not implemented.

### 4.2 Feasibility assessment per range

| Range | Strategies newly needed (across classes) | New major machinery | Parity reachability | Main risks |
|---:|---|---|---|---|
| 2 | dfast (<=256K) | full cparams table + strategy/S/TL; fast mls4; fromBorders; fast dict cap | **High** | fromBorders, mls4, dict cap, job size 4 MiB |
| 4 | greedy (<=256K, <=16K) + wider dfast | row/chain greedy finder (lazy generic depth 0), row salt/cache, byChunks1, heuristic mult 7, widened dfast/CDict tables | **High for dfast rows; Medium for greedy rows** | row matcher exactness, DDS for greedy dicts, buffer/table cap |
| 5-10 | greedy/lazy/lazy2 + btlazy2 | lazy depths 1/2, row+chain, all dict modes, btlazy2 DUBT, sequence cost model, byChunks1/2, row salt; DDS | **Medium-High** (large but deterministic; no post-splitter) | cost-model integer exactness, row candidate order/salt, lazySkipping, DDS CDict memory, buffer sizing |
| 11-12 | btopt + btlazy2 (default lazy2 already) | optimal parser, price model (bit weights), HC3, opt state, dictionary symbol-cost seeding | **Medium** | price math, stats scaling, HC3/bt match list, dictionary seeding, 40 MiB tables |
| 13-15 | btopt/btultra/btlazy2 | btultra optLevel2 (frac weights, extra literal lookahead), HUF optimalDepth, minGain shift7, literals floor 16, **post-sequence splitter + entropy estimator + repcode reconciliation** | **Medium-Low** | post-splitter estimator exactness (depends on HUF/FSE estimates and tie order), multi-block emission refactor, 64 MiB tables |
| 16-19 | btultra2 (+ btultra default 18) | two-pass first-block stats, post-splitter default W≥17, minGain shift8/floor 8, dict btultra2→btultra mapping | **Medium-Low** | distance to 13-15 plus two-pass; 80 MiB tables; memory/API |
| 20-22 | btultra2 at W25-27 | `--ultra` CLI gate, LDM auto, 160-640 MiB + 64 MiB tables, W>8 MiB | **Low / not recommended** | LDM, memory, Reader default window, RFC 8 MB recommendation |

- **Where klauspost differs** (competitor context, not a parity target):
  klauspost v1.18.1 has four encoder classes (`EncoderLevelFromZstd` in
  `encoder_options.go:188-199`: level <3 = SpeedFastest, 3-5 = SpeedDefault,
  6-9 = SpeedBetterCompression, >=10 = SpeedBestCompression), each with
  fixed windows (4 MiB at Fastest, 8 MiB otherwise) and fixed 64 KiB blocks
  at Fastest (`encoder_options.go:217-240`), and entirely different
  match-finder/entropy decisions.  It never emits the C CLI's bytes at any
  level; its usefulness is as the speed/ratio competitor (bench arms:
  level 4-5 compare to its SpeedDefault, 6-9 to SpeedBetterCompression,
  10+ to SpeedBestCompression; level 2 SpeedFastest) and as the strict
  decoder oracle.  Its decoder's `WithDecoderMaxWindow(1<<23)` in
  `scripts/zstd_klauspost/main.go` matches our 8 MiB limit; levels 20-22
  frames (>8 MiB windows) would need a larger cap if ever added.

### 4.2.1 Competitor inventory (what each arm's numbers mean)

- **zstd C v1.5.7 (libzstd + CLI)**: the reference, the byte-parity oracle
  for every landed level, and the native performance ceiling.  Its
  `ZSTD_compress2`/CLI arm at level N is the same algorithm and parameter
  row; a fleet number against it is "how close to C at that exact level".
- **klauspost/compress v1.18.1 zstd (Go)**: the performance-class target
  from the plan, but only four encoder classes with fixed 4/8 MiB windows
  and 64 KiB Fastest blocks; `EncoderLevelFromZstd` maps level 2→Fastest,
  3-5→Default (dfast), 6-9→Better, 10+→Best.  Its encode arm at a given
  C level is the nearest class, not the same algorithm; it is never a
  byte-parity target.  Its decoder is the strict-window oracle (8 MiB cap).
- **Zig `std.compress.zstd`**: decoder only (no encoder in 0.16/0.17);
  it remains a decode baseline, not an encode competitor.
- **CPython `compression.zstd` / libzstd 1.5.7**: a decoder wrapper over
  the same C library used as an independent frame-check oracle; no
  separate encode arm is needed.
- **libdeflate / zlib-ng / google/snappy C++ / Go stdlib**: no zstd
  encoder; they are flate/snappy competitor arms, not zstd encode rows.

### 4.3 Recommended target set and landing order

1. **Target set**:
   - **Must**: levels 1-4 byte-pinned (level 2 and 4 new; finish the
     fast/dfast/greedy band; low table memory ≤2.6 MiB).
   - **Recommended next**: levels 5-10 (≤20 MiB tables, no optimal parser,
     no post-splitter; covers greedy/lazy/lazy2 and btlazy2 at W14).
   - **Then if the goal is the full CLI 1-19 scale**: 11-12 (opt parser),
     13-15 (post-splitter + btultra), 16-19 (btultra2).  Gate each on
     memory/API acceptance and parity sweep; 12-15-19 memory grows
     40→64→80 MiB tables and speed drops sharply.
   - **Leave `error.Unimplemented`**: levels 20-22 (regardless of 1-19
     landing), and any level whose parity sweep is not green (never a
     silent alias; if a range stalls, leave its upper levels unimplemented
     rather than partial-class support).
2. **Landing order** (each slice byte-pinned before the next starts):
   - **S1**: core params table + strategy plumbing + level 2 (plus fast
     mls4, fast dict cap, `fromBorders`, byChunks1 skeleton if shared).
   - **S2**: greedy finder + row/chain lazy infrastructure + level 4
     (dfast widened tables + greedy rows; dictionary DDS can be staged in
     S3, with level-4 greedy dictionary either held to S3 or refused).
   - **S3**: dictionary architecture + DDS (`greedy..lazy2` CDict) and
     level-2/4 dictionary parity, then DDS rows for 5-12.
   - **S4**: lazy/lazy2 + btlazy2 + sequence cost model + byChunks2 →
     levels 5-10.
   - **S5**: optimal parser + price model + HC3 + byChunks3 → levels 11-12.
   - **S6**: post-sequence splitter + btultra + HUF optimalDepth/minGain →
     levels 13-15.
   - **S7**: btultra2 two-pass first block → levels 16-19.
   - **S8 (deferred)**: LDM + `--ultra` + huge-table allocation → 20-22.
   - Cross-cutting after each slice: golden fixtures (base64), oracle
     rows, fuzz targets (off-by-one/offset/window/rebase), README/AGENTS
     API notes, 32-bit probe if indices grow.

## 5. Dictionary path implications (all ranges)

- **CLI behavior** (source-verified and probe-verified):
  - `fileio.c:1181` calls `ZSTD_CCtx_setParameter(..., ZSTD_c_enableDedicatedDictSearch, 1)`
    unconditionally.  `ZSTD_createCDict_advanced2` turns that into DDS
    only when `ZSTD_dedicatedDictSearch_isSupported` passes: strategy
    greedy..lazy2, `hashLog > chainLog`, `chainLog <= 24`
    (`zstd_compress.c:7677-7710`); before the check it adds
    `ZSTD_LAZY_DDSS_BUCKET_LOG = 2` to hashLog for greedy..lazy2, which
    makes even the 16 KiB class (H14=C14) supported.  Otherwise it falls
    back to normal CDict params.
  - DDS always attaches (`ZSTD_shouldAttachDict` returns
    `dedicatedDictSearch || ...`, `:2309-2323`); the frame's own tables use
    reverted (H-2) params, and DDS dictionary buckets are searched by
    `ZSTD_dedicatedDictSearch_lazy_search` (`zstd_lazy.c:529-620`).
  - Normal attach/copy cutoffs (`attachDictSizeCutoffs`,
    `zstd_compress.c:2295-2307`): 8 KiB fast, 16 KiB dfast, 32 KiB
    greedy/lazy/lazy2/btlazy2/btopt, 8 KiB btultra/btultra2; a streaming
    writer (unknown source) always attaches.  Attach adopts the CDict's
    table widths and minMatch with the frame's window; copy sets the
    frame's tables from the CDict (tag-stripped for fast/dfast; row tag
    table + salt 0 preserved for row; chain copied for chain/bt).
  - CDict params (`ZSTD_createCDict_advanced2`,
    `zstd_compress.c:5660-5710`, `:7677-7692`; `dictSize` is the whole
    dictionary file's length for a formatted dictionary, the
    `cdict->dictContentSize` existing `match_compress.dictParams` documents):
    the **non-DDS** branch
    calls `getCParamsFromCCtxParams(..., UNKNOWN, dictSize, createCDict)`
    (row size = `dictSize + 499` from the UNKNOWN+500 wrap; adjust treats
    source as 513 bytes).  The **DDS** branch instead calls
    `ZSTD_getCParams_internal(level, 0, dictSize, createCDict)` with
    `srcSizeHint = 0` (row size = `dictSize`, adjust source = 0, not 513),
    then adds `+2` to hashLog for greedy..lazy2.  Both then resolve
    `useRowMatchFinder` from the resulting cparams windowLog (>14).  Attach
    mode creates a source-only class; copy includes dict size.  Existing
    `match_compress.dictParams/forSourceAttached/forSourceCopied` encode
    the non-DDS rule for levels 1/3; generalize them (including the DDS
    row-size difference) to strategy/row/bt/opt.
  - The CLI builds a local CDict with `cdict->compressionLevel = 0`
    (`ZSTD_createCDict_advanced_internal`), so `ZSTD_compressBegin_internal`
    always takes `ZSTD_resetCCtx_usingCDict` → attach or copy, never the
    content-insert path (`zstd_compress.c:5238-5261`); for DDS that is
    attach.  A user using `ZSTD_createCDict` with a nonzero level would
    instead re-insert for large sources; our oracle uses the CLI path.
  - Probe/CLI confirmation: with a 110 KiB trained dictionary on 100 KiB
    RFC-7932 text at level 6, `ZSTD_c_enableDedicatedDictSearch=1`
    produced a frame byte-identical to `zstd -D bigdict.bin -6` (19,549 B)
    while DDS=0 produced 19,620 B; DDS changed output at levels 5-10 but
    not dfast level 4 or btlazy2/btopt 11-13 (unsupported → fallback).
- **Per-range dictionary impact**:
  - 2: fast/dfast CDict only; widen fast table cap for H16; no DDS.
  - 4: dfast rows widen caps to H18/C18; greedy rows (<=256K/<=16K) need
    DDS + row/chain dictMatchState/extDict; dictionary parity for greedy
    rows depends on S3.
  - 5-12: greedy/lazy/lazy2 all DDS (huge CDicts: default row H19-23,
    +2 bucket hash → e.g. level 12 176 MiB with row tag/chain if enabled);
    btlazy2 normal CDict (32 KiB cutoff), H/C tables 3-64 MiB; btopt
    (11-12 16K class) normal CDict 32 KiB cutoff + symbolCosts seeding.
  - 13-15: btlazy2/btopt/btultra normal CDict (cutoffs 32/32/8 KiB);
    post-splitter emission interacts with dictionary entropy tables;
    opt price seeding from dictionary HUF/FSE tables; DUBT better-dict
    match and bt dictMatchState trees.
  - 16-19: btultra2 with dictionary falls back to btultra (no two-pass),
    normal CDict 8 KiB cutoff; opt parser seeding; bt proxy maps.
- **Architecture conclusion**: `zstd.Dictionary` (borrowed parse value,
  pinned `@sizeOf` 947,824 B) should remain the entropy/content parse.  Do
  not add per-level DDS/CDict/bt tables to that value: level 12 DDS alone
  is ~176 MiB and a single `Dictionary` is shared across calls/levels.  A
  match-state preparation step belongs in the encoder (per-encode scratch/
  buffer, or an explicit `Prepared`/workspace value the caller allocates)
  before any level ≥4 dictionary frame can be byte-pinned.  If the parent
  wants a smaller first delivery, implement levels 2 and 4 no-dict first,
  and for `.dict` with levels whose DDS path is not yet implemented either
  return an explicit error or document round-trip-only (do not silently
  claim CLI parity).

## 6. Oracle extensions

Current `scripts/zstd_oracle.py`: 15 inputs with a parity flag, both public
forms at levels 1 and 3 (`_inputs()`/`check_level()`), decode through CLI
`-d`, klauspost `DecodeAll`+stream, our decoder, plus the dictionary row
block (CLI-trained, mismatch matrix, §5 boundary; its count is in the
script's `checked` summary).  The harness
(`src/zstd/oracle.zig`) and `scripts/zstd_klauspost` are spawned per row;
`parseLevel` currently accepts only enum 1/3.

### 6.1 Proposed oracle rows (keep it fast)

- **Per-level input slice** (all implemented levels): a compact set that
  covers every class and both sides of every boundary the finder switches
  on:
  - `empty`; `text` 4 KiB; `text` 16 KiB; `text` 16385 B (row-MF enable
    boundary); `text` 64 KiB; `text` 65537 B (post-splitter W17 boundary);
    `rfc8878` 110 KiB (<=128K class, post-splitter); `rfc7932` prefix
    200 KiB (<=256K class, greedy/btopt post); `rfc7932` full 390 KiB
    (default class, pre/post); `mixed` 1.5 MiB (splitter stress; only
    parity-enabled once splitters match; otherwise round-trip);
    `random` 4 KiB; `rle` 133 KiB (crosses 128K class); `long text` 274 KiB
    (default class); plus `long text 2 MiB` and `9 MiB above-job-size`
    only for anchor levels (2,3,4,5,8,12,15,19) so high-level CPU stays
    bounded.  Measured CLI cost at 100-390 KiB: level 12 ~6-11 ms, level
    15 ~9-23 ms, level 19 ~22-66 ms on this host, so a 12-input × 12-level
    matrix is seconds, not minutes; keep the >1 MiB rows anchored.
- **Forms**: one-shot `encode-oneshot` vs CLI file form (`zstd -N file -o
  out`) is the byte-parity row; `Writer` (`encode-stream`) is round-trip
  through CLI/kp/our decoders for levels ≥2 (level 1 keeps its pipe pin);
  CLI pipe form (`zstd -N -c`) is decoded through our Reader/example
  (round-trip only for new levels; empty pipe divergence TE12 stays).
  Make the file/pipe distinction explicit in the script's failure text.
- **Size-class boundaries**: encode the exact sizes above (`16 KiB`,
  `16385`, `64 KiB`, `65537`, `128 KiB`, `131073`, `256 KiB`, `262145`)
  in a parameterized parity test at every level so the table-select and
  row/post gates are hit deterministically; compare against CLI and record
  the frame's Window_Descriptor/block layout (a tiny Python walker like the
  one used in this research is useful in the oracle failure path).
- **Job-size rows**: compute `jobLog` from the adjusted W (formula in
  §2.4); mark a row parity-only when `src_len <= 1<<jobLog` and
  round-trip-only above it.  For a known file this is usually the row's
  class-adjusted W; e.g. 9 MiB is above job size for levels 2-8 (W≤21,
  job ≤8 MiB) but below job for 9-19 (W22/23 → 16/32 MiB).  Avoid
  spending high-level CPU on multi-job rows.
- **Dictionary rows**: keep the trained dictionary + zero-weight + raw
  rows; extend the level loop only for levels whose dictionary path is
  implemented.  Add source-size rows at 8 KiB/16 KiB/32 KiB ±1 (attach
  cutoffs by strategy) and a 110 KiB dictionary row for DDS (levels where
  greedy..lazy2; level 4 greedy and 5-12), and verify our frame == CLI
  `-D dict -N` file form.  Writing harness `encode-dict`/`encode-stream-dict`
  must accept the new level argument and allocate the level-sized buffer
  (or use the alloc pump).
- **Level coverage selector**: keep the default oracle fast by running
  the compact 8-10 shape set at every implemented level and the full 15-shape set only at anchor levels; allow `ZSTD_ORACLE_LEVELS` or a
  `--levels` flag for a full sweep in CI on demand.  Record the row counts
  in the oracle's summary line (existing style).
- **Harness changes**: `zstd-oracle` `parseLevel` accepts the implemented
  numeric levels (or enum tags) and `Writer` picks the level's
  `defaultWindowLog`; arena allocations for 40-90 MiB `Writer.Buffer` per
  call are acceptable for a process-per-row harness but the one-shot
  path should use the same caller-buffer/alloc API the public sketch
  settles.

## 7. Fixture inventory

| Source | License | What it carries | Usefulness for levels |
|---|---|---|---|
| `facebook/zstd` v1.5.7 `tests/` (~2.4 MB) | BSD-3-Clause / GPL-2.0 dual (repo `LICENSE`/`COPYING`); choose BSD-3 with attribution in `THIRD_PARTY.md` | `golden-compression/` (HTTP 1.2K, block-splitter corruption 256K, huffman-larger 143B, large lit/match 195K), `golden-decompression/` (4 frames), `golden-decompression-errors/` (3), `golden-dictionaries/`, `dict-files/`, `cli-tests/` including `compression/levels.sh`, `row-match-finder.sh`, `dictionaries/golden.sh`; `tests/fuzz/` round-trip harnesses; `playTests.sh`, `fuzzer.c`, `decodecorpus.c` | Good for decoder regression and splitter dictionary fixtures; **no per-level golden encoder frames**.  Upstream checks round-trip/size ordering, not byte parity. |
| `facebook/zstd` v1.5.7 CLI/CPU source | BSD-3/GPL-2 | `clevels.h`, finders, `zstd_opt.c`, `zstd_preSplit.c`, `zstd_compress_superblock.c`, `zstd_ldm.c`, `zstdmt_compress.c` | Authoritative algorithm source; reimplement per BSD-3 with attribution. |
| Pinned CLI `/nix/store/...-zstd-1.5.7-bin/bin/zstd` | BSD-3/GPL-2 | Runnable file/pipe forms, `--show-default-cparams`, `--train`, `--ultra` | Generate new `.base64` golden fixtures and live oracle rows. |
| Existing repo fixtures `src/zstd/testdata/` + `golden.zig` | repo MIT (upstream-derived fixtures retain notices) | `dict-*` trained/zero-weight/missing-symbol fixtures; `oracle-prose.txt`, `oracle-readme.txt`; `golden.zig` `encode_*`/`encode_stream_*` groups and `fuzz.zig` bad rows | Extend with per-level golden frames (base64 + `build.zig` fixtures manifest, `src/zstd/testdata/*.base64`), per-class boundary frames, and fuzzer inputs. |
| klauspost/compress v1.18.1 module cache | BSD-3-Clause | Go decoder + four encoder classes | Decoder strict-window oracle and competitor arms; no golden frames to copy (different bytes by design). |

House rule: no binary files in git; new golden frames land as single-line
base64 `.base64` files in `src/zstd/testdata/` and are decoded by
`build.zig`'s `fixtures` manifest (`src/zstd/golden.zig` comment records
the pinned CLI verdict).

## 8. Slice plan

Preconditions for every slice: parent-owned API sketch/README update (level
type/ceiling, buffer ownership, dictionary match-state, splitter/post
policy) and the corresponding decisions in §9.  Each slice preserves
level-1/3 bytes; any byte change to an existing frozen fixture must be
explained (e.g. `fromBorders` making level 1 match CLI on a previously
excluded row, not a regression).

| Slice | Files (new/changed) | Work | Acceptance |
|---|---|---|---|
| **S1 core + level 2** | `src/zstd/match_compress.zig` (Params/table/adjust, fast mls4, fast dict cap), `dfast_compress.zig`, `block_compress.zig` (dispatch), `encode.zig`/`Writer.zig` (level/params/buffer hook), `split_compress.zig` (`fromBorders`), `literals_compress.zig`/`sequences_compress.zig` (strategy threading no emission change), tests/`golden.zig` | Full 4×22 table + adjust rules; level 2 params all classes; fast mls4; fromBorders; job-size/chunk notes; 2 dictionary parity; freeze level-2 fixtures | Unit table test (all rows vs C `--show-default-cparams` recorded values); level 2 file parity across boundary sizes up to 4 MiB no-dict and dict (attach/copy); Writer round-trip; existing level 1/3 tests and oracle green (fromBorders may add previously excluded parity rows only after verifying bytes); `just test`, lint, oracle |
| **S2 greedy + level 4** | new lazy finder module (e.g. `lazy_compress.zig` or extended `match_compress.zig`: HC + row search + lazy generic depth 0, noDict/extDict, row table/tag/salt/cache), `split_compress.zig` byChunks1, `sequences_compress.zig` heuristic mult by strategy, `dfast_compress.zig`/`Dictionary.zig` table caps H18/C18, `block_compress.zig` dispatch, `encode.zig`/`Writer.zig` buffers | Level 4 dfast rows + greedy rows (W14 chain + W18 row); dfast table widening; dictionary dfast paths; hold greedy-dict rows for S3 or implement DDS here; tests | Level 4 file parity for default/128K dfast and 256K/16K greedy across boundary sizes; 16 KiB row/chain boundary and 256 KiB pre-splitter row; fuzz round-trip/offset invariant; buffers sized; oracle rows; level 2 unchanged |
| **S3 dictionary + DDS** | dictionary match-state storage API; `Dictionary.zig` (entropy parse stays; match tables built into encoder scratch/prepared value); new DDS loader/search; `block_compress.Dict`/scanner dispatch; oracle dict harness modes | DDS for greedy..lazy2 (level 4 greedy and 5-12), attach/copy rules, 32 KiB/8 KiB cutoffs, dict class/DICTID parity; level 2/4/5+ dict rows; memory bounds/documented | CLI `-D dict -N` byte parity on trained/raw/zero-weight dictionaries for implemented levels with sources around cutoffs; our/CLI/kp decode; mismatch/expiry rows unchanged; no Dictionary size blowup (assert size) |
| **S4 lazy/lazy2 + btlazy2 + cost model → 5-10** | lazy module depths 1/2 + extDict/dict modes/row variants; `btlazy2` DUBT + `reduceTable_btlazy2`; `sequences_compress.zig` cost model (kInverseProbabilityLog256, cross/fse/ncount/entropy costs); `literals_compress.zig` preferRepeat strategy gate; `split_compress.zig` byChunks2; `block_compress.zig` minGain strategy (still 6); buffers | Levels 5-10 all classes no-dict + dict (if S3); cost model; row salt/cache exactness; splitters; memory accounting; fuzz offsets/roundtrip | Byte parity 5-10 per class including 16K/16K+1, 128K/256K boundaries, cost-model-heavy text, btlazy2 small-class; dict parity rows; oracle; 32-bit probe/rebase; tests/lint |
| **S5 optimal parser → 11-12** | new `opt_compress.zig` (or split opt/tree/price): btopt optLevel0, price model, HC3, opt state, match table; `split_compress.zig` byChunks3; dictionary symbolCosts seeding; dispatch | Levels 11-12 all classes (btopt 16K class, btlazy2 128/256K, lazy2 default); tables ~149 KiB opt state; memory | Byte parity 11-12 all classes incl 16K class L3 hash3; price-model unit vectors; dict parity for btopt if S3; oracle; buffer checks |
| **S6 post-splitter + btultra → 13-15** | `block_compress.zig` multi-block emission refactor + post splitter (`deriveBlockSplits`/estimator/`compressSeqStore_singleBlock`/resolveOffCodes), entropy metadata estimator; `opt_compress.zig` optLevel2; `huff0_compress.zig` HUF_optimalTableLog optimalDepth; `literals_compress.zig` floor/minGain; `block_compress.zig` minGain shift; `sequences_compress` cost already | Levels 13-15 all classes; post-splitter gating by strategy/W; btultra; HUF optimal depth; dictionary bt paths/symbolCosts | Byte parity 13-15 classes incl 70K/100K/200K post-split rows (<256K class), >64K default; estimator unit vectors; rep reconciliation tests; oracle; fuzz partitions/checksum; README/AGENTS |
| **S7 btultra2 → 16-19** | `opt_compress.zig` two-pass first block; HUF optimalDepth default; post splitter default; btultra2 dict→btultra mapping; buffer/memory caps | Levels 16-19 all classes; two-pass semantics; post splitter default; tests | Byte parity 16-19 incl first-block 2-pass vs subsequent blocks, >64K default inputs, post splitter, class boundaries; oracle; 32-bit probes; memory docs |
| **S8 (deferred) 20-22** | `ldm_compress.zig` gear hash/rolling sequences; `--ultra` oracle; huge buffer/alloc API; Reader window note | Not recommended; only on parent request | N/A until scheduled |

Cross-cutting per finder slice: new `fuzz.zig` targets (round-trip + offset
< declared Window_Size invariant + one-shot vs Reader agreement); new
`golden.zig` groups (base64 + CLI verdict); `just zstd-oracle` rows;
README/AGENTS/CHANGELOG updates; `just check`/lint/oracle; `check-32`
when index/offset arithmetic grows.

## 9. Open decisions ranked for the parent

1. **Level API representation and ceiling before the README sketch.**
   Current code is an enum `{"1","3"}` with no `error.Unimplemented`
   (`encode.zig:41-72`), while `plan.md` M9 describes a numeric 1-19
   scheme.  Decide: `level: u8` with explicit `Error.Unimplemented` for
   unlanded/20-22, or an expanded enum (each implemented level a tag; no
   runtime unimplemented), and whether the public range is 1-19 or a
   smaller set.  *Recommendation:* accept numeric 1-19 at the API boundary
   with `Unimplemented` for the unlanded tail (or enum tags for only the
   landed levels; state it in README), leave 20-22 unimplemented, and fix
   the plan/README contradiction in the same API change.
2. **Table/buffer ownership and memory ceiling.**  Levels 5+ need 2.5-80
   MiB finder tables (Writer with history ~5-90 MiB); `compress` currently
   stack-allocates `encode.Buffer` (1.375 MiB) and `Writer.Buffer` is
   parameterized only by `window_log`.  Decide the API shape: comptime
   `Buffer(level, window)` types, a runtime-level buffer/allocator pump
   (`compressAlloc`/`Writer.streamAllAlloc`), or a maximum supported level
   chosen to bound memory.  *Recommendation:* make large per-level tables
   caller-owned/allocator-owned (no stack default), add explicit
   level-aware buffer constructors, and cap at a level whose worst table is
   acceptable (if 1-10: ≤20 MiB; if 1-12: 40 MiB; 1-15: 64 MiB; 1-19:
   80 MiB).
3. **Dictionary match-state architecture and DDS parity.**  The CLI always
   sets `enableDedicatedDictSearch=1`; greedy/lazy/lazy2 dictionary output
   changes (verified level 6), and DDS CDicts are up to ~176 MiB.  The
   shared 947,824-byte `Dictionary` cannot hold per-level tables.  Decide:
   build CDict/DDS/tree tables into encoder-owned scratch per call; whether
   to introduce a prepared-dictionary type; and whether levels ≥4 `.dict`
   are byte-pinned (requires DDS slice) or refused/round-trip-only until
   then.  *Recommendation:* keep `Dictionary` as parse-only; build match
   tables per encode in caller workspace; land DDS as S3 before claiming
   dictionary parity for 4-12; for level 4 greedy dictionaries gate on S3.
4. **Target set/scope: 1-4 only, 1-10, 1-12, 1-15, or 1-19.**  Level 4
   already pulls in row/chain lazy infrastructure; 11-12 pulls in the
   optimal parser; 13-15 pulls in the post-splitter + btultra + HUF
   optimal depth; 16-19 adds btultra2; 20-22 adds LDM/--ultra/huge memory.
   *Recommendation:* commit to 1-4 first (with fromBorders), then 1-10 if
   the buffer/DDS decisions clear; schedule 11-12 and 13-19 only with
   explicit acceptance of the opt parser/post-splitter complexity and
   memory; leave 20-22 unimplemented.  Do not partially implement a level
   for some size classes.
5. **Splitter/post-splitter parity policy.**  `fromBorders` is missing for
   level 1 and level 2 fast; `byChunks1/2/3` are missing for greedy/lazy/
   lazy2/btopt; post-splitter is required for full parity of 13-15 in the
   ≤256K/≤128K classes and 16-19 above 64 KiB.  Decide whether to port
   them (and update TE8/README exclusions) or keep those rows
   round-trip-only.  *Recommendation:* port `fromBorders` in S1 (fixes
   level 1/2 parity holes; check frozen fixtures), implement all byChunks
   levels alongside their strategies, and treat the post-splitter as a
   hard requirement for any level ≥13; if not porting post-splitter, cap
   the pin at 12 and leave 13+ unimplemented.
6. **Parity pin scope (threading, job size, pipe/Writer, dictionaries).**
   Confirm the pin wording per level: CLI v1.5.7 file form, default
   threading, ≤ adjusted job size; Writer level-1 pipe pin only, new
   levels round-trip class; dictionary rows per implemented path; exact
   size-class boundaries in the oracle.  *Recommendation:* adopt §4.1;
   add `--single-thread`-vs-default exclusivity text to the README; keep
   `just zstd-oracle` fast via anchor levels and small compact rows.
7. **DDS/row salt edge cases and context reuse.**  Row frames use a salt
   derived from `(hashSalt, hashSaltEntropy)` that changes on context
   reset and is 0 for CDicts; our per-frame `Writer` starts fresh, matching
   CLI's one-file-one-frame process, but reused C contexts/jobs would
   differ.  Confirm we pin only the fresh-frame class and document that
   context reuse is not replicated.  *Recommendation:* fresh-frame salt
   constant 0x835892b4bb2cae74 for no-dict row frames (and CDict/copy salt 0), test it, and scope MT multi-job rows out of parity.
8. **Level 13+ dictionary and btultra2 fallback semantics.**  Decide
   whether to support `.dict` for btlazy2/btopt/btultra/btultra2 (normal
   CDict attach/copy cutoffs 32/32/8 KiB, opt symbolCosts seeding,
   btultra2→btultra under dict) or defer all dictionary support above 4
   until a dedicated slice.  *Recommendation:* defer; keep dictionary parity
   at levels where it is implemented, document the rest as not byte-pinned
   (or return `error.Unimplemented` for `.dict` above the landed dict
   level) rather than silently diverging from `zstd -D`.
9. **`Reader` window default for high-level CLI frames.**  Levels 20-22
   emit Window_Size >8 MiB; `Reader` default is 8 MiB and correctly returns
   `WindowTooLarge`; a caller can supply a larger `Buffer`.  Confirm
   documentation/limitations if 20-22 remain unsupported.  *Recommendation:*
   leave default 8 MiB, document that 1-19 frames fit exactly (W23), and
   keep 20-22 unimplemented.
10. **Golden fixture policy and API default level.**  Decide where
    per-level `.base64` goldens live and whether `Options.level` default
    stays `@"1"`/1 (current README says default level 1).  *Recommendation:*
    keep level 1 default, extend `golden.zig` encode groups with per-level
    class-boundary fixtures and CLI verdict comments, and save the full
    sweep as oracle rows (not every byte per level in unit fixtures).

## 10. Open questions the spec leaves unstated

- RFC 8878 does not define levels, strategies, `clevels.h` rows, block
  splitting, or parameter adjustment; all level semantics are the reference
  implementation's, so "conformance" at a level is a byte-pin to facebook/zstd
  v1.5.7, not an RFC requirement.  A future zstd release may change bytes
  at any level (the 1.5.7 changelog explicitly changed dfast levels 3-4 and
  block boundaries); the pin is version-locked.
- RFC §3.1.1.1.2 leaves encoder window choice above 8 MB to implementation
  recommendation only; the reference's 20-22 tables choose 32-128 MB, so
  conformance and interoperability (decoder memory limits) point in
  different directions.
- The reference's decoder accepts 12-bit Huffman code lengths and other
  leniencies (DT9/DTs in the dictionary notes) that the RFC's 11-bit and
  strict rules reject; the encoder never emits 12-bit trees (`LitHufLog=11`),
  but oracle fixtures must keep separating the two policies.
- The C's old-decoder workaround (TE10) and unstable Huffman tie order
  (TE11) are unchanged across strategies; at btultra+ HUF optimal-depth
  search and post-splitter estimates may expose tie-order differences more
  often, so byte pins outside the covered rows can differ in tree/partition
  choices while still conforming.
- Whether a CLI built without `--ultra` is considered part of the target
  API scale (1-19) or whether the library should expose 20-22 as well is a
  product choice, not a spec constraint.

## 11. Verification log (commands and selected outputs)

All commands run in `/tmp/zstd-levels-research`; the scratch tree was
removed after this file was written.

- `zstd --version` → `*** Zstandard CLI (64-bit) v1.5.7, by Yann Collet ***`.
- `zstd --show-default-cparams -{1..19} -c <file>` for sparse files of
  16 KiB, 128 KiB, 256 KiB, 1 MiB, 8 MiB, 64 MiB: every row matched
  `clevels.h` + `ZSTD_adjustCParams_internal`; boundary rows above confirm
  level 2 dfast at 256 KiB and level 4 greedy at 256 KiB/16 KiB.
- `zstd --ultra --show-default-cparams -22 -c f-128M` → W27 C27 H25 S9 L3
  TL999 btultra2; `-22` without `--ultra` prints "compression level higher
  than max, reduced to 19".
- CLI block walker over RFC-7932 text (389,979 B), levels 1-19: level 15
  (btlazy2) 4 blocks/97,122 B vs level 16 (btopt) 15 blocks/91,994 B;
  RFC-8878 112,425 B: level 15 1 block/24,453 B vs level 16 2 blocks/
  23,684 B; level 18/19 3 blocks on RFC-8878 (post-splitter).
- 10 MiB RFC-7932-class text repeated twice at levels 5/6/8/12/13/16:
  repeated runs and `-T1/-T2/-T4` all identical; default threading differs
  from `--single-thread` at every tested level (job/chunk boundaries,
  sizes e.g. L6 135,344 vs 103,946; L16 93,757 vs 93,619) — confirms the
  pin must be the default-threading class and job-size scoped.
- C probe (`probe3.c` against `libzstd.a`):
  - row matcher: at 10,000/16,000 B sources `auto == disable != enable`
    (W14 chain); at 16,385 and 100,000 B `auto == enable != disable` (row).
  - post splitter: at 70K/100K B RFC-8878, levels 13-19
    `auto == enable != disable`; 40K level 14/15 `auto == disable`; level 12
    (btlazy2 in class 2) `auto == disable` with `enable != auto` at 70K/100K.
  - pre splitter: auto vs no-split differed on RFC-7932 390K at levels
    1,2,5-19; probe5 mapped auto level 1/2 to `fromBorders` (configured 2),
    level 3/4 to `byChunks0` (configured 3), level 5 to `byChunks1`
    (configured 4); `splitLevels[]` lines 4555 for the rest.
  - DDS: 100 KiB RFC-7932 + 110 KiB trained dict: level 6 dds1 19,549 B vs
    dds0 19,620 B, and CLI `-D bigdict.bin -6` file output equals dds1
    byte-for-byte; dds changed levels 5-10 (supported greedy..lazy2),
    not dfast/btlazy2/btopt levels.
- `ZSTD_estimateCCtxSize` (C probe) per level listed in §2.5; table byte
  counts derived from row params and allocation rules, cross-checked against
  those estimates (e.g. L15 64 MiB row matches 67.6 MB estimate; L19 80 MiB
  matches 85.2 MB; L22 705 MB incl. LDM).
- Existing-tree status read from `src/zstd/encode.zig` etc; no source
  changes were made in this stage.

## 12. Handoff summary for the parent

- **Path written**: `docs/slop/research/zstd-levels-notes.md` (this file
  only; no src/shared edits, no commit, no repo tests/lint run).
- **Decisions gating the API sketch** (§9, in order): level type/ceiling;
  buffer/allocator ownership and max table memory; dictionary match-state
  architecture + DDS; target set (recommend 1-4 then 1-10/1-12, 13-19 only
  if post-splitter/opt accepted; 20-22 Unimplemented); splitter
  fromBorders/byChunks parity; oracle pin scope; row-salt/fresh-frame
  scope; high-level dictionary policy; Reader window note; golden fixtures
  + default level.
- **Highest-risk parity items**: post-sequence block splitter estimator
  and repcode reconciliation (13+); optimal parser price model/dict seeding
  (11+); DDS CDict layout/row salt (4-12 dict); row lazy candidate order &
  lazySkipping (4-12); pre-splitter rates/fromBorders; sequence cost model;
  HUF optimalDepth/minGain shifts; job-size/threading scope.
- **Slice order**: S1 core+level2 (with fromBorders, fast mls4) → S2 greedy
  +level4 (row/chain, byChunks1, widened dfast) → S3 dictionary/DDS →
  S4 lazy/lazy2/btlazy2+cost model → 5-10 → S5 opt parser → 11-12 →
  S6 post-splitter+btultra → 13-15 → S7 btultra2 → 16-19; S8/LDM/20-22
  deferred/unimplemented.
