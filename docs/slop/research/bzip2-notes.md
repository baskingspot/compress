# bzip2 research notes

The research stage of the codec development loop for bzip2 (`docs/slop/plan.md`,
"The codec development loop"). bzip2 has **no official published specification**:
the format is defined by libbzip2 1.0.8's source and the files it writes, with
Joe Tsai's 2016 "Bzip2: Format Specification" as the de facto written
description. Every requirement row below therefore cites the reference source
site (file and line) and, where it exists, Tsai's section. Where the informal
spec is silent or the implementations disagree, the divergence is recorded as
a decision for the parent (T-rows and OQ-rows), never silently picked. The
repo-shape precedents are `brotli-notes.md` (codec-scale format study, T/OQ
registers, verified oracles) and `containers-notes.md` (gzip/zlib boundary and
checksum posture).

## 0. Provenance

### 0.1 Vendored spec: none (candidate assessment)

`docs/specs/README.md` provenance row: **no row added** — no file is vendored
into `docs/specs/`. The candidates checked:

- **Joe Tsai, "Bzip2: Format Specification" (revised 2016-03-17)**, the
  canonical unofficial spec, shipped in dsnet/compress as
  `doc/bzip2-format.pdf` (1.0 MB, 28 pages) and
  `doc/bzip2/bzip2-format.docx` (530 KB). Its own Introduction: "This is not
  an official specification and presents the reverse engineering work of Joe
  Tsai... The reference C implementation used to derive this work is
  bzip2-1.0.6." The repository is BSD-3-Clause (Copyright © 2015, Joe Tsai and
  The Go Authors, `LICENSE.md`), so the license is clean (no GPL/LGPL), but the
  document has **no plain-text or Markdown form**: both files are binary
  Office/PDF containers with embedded diagrams (docx `word/media/image1..9.png`;
  docx word count 9,245, 52,698 chars), and the repo rule is no binary files
  in git (`scripts/check_binary_files.py`). A text extraction would be a
  derived, edited document, not the verbatim spec text `docs/specs/` requires
  (its `README.md`: "Verbatim spec text, fetched once, never edited"). It is
  also explicitly incomplete on the corners that matter (randomization: "not
  covered in this document"; based on 1.0.6).
- **libbzip2 1.0.8 source docs** (`manual.xml`/`manual.html`/`bzip2.txt`,
  bzip2 license, SPDX `bzip2-1.0.6`, a permissive BSD-4-Clause-style license —
  **not GPL/LGPL**; `LICENSE` fetched and read). They document the CLI and the
  library API, not the wire format: the closest section is "Limitations of the
  compressed file format" (`manual.xml` `id="limits"`), and `grep` for the
  magic constants in `manual.xml`/`bzip2.txt` returns nothing. Not a format
  spec; nothing to vendor.
- **No RFC, no IETF draft, no official text spec exists** (bzip.org: "There is
  no formal file format or specification"; Library of Congress FDD000600 says
  the same and cites Tsai's PDF plus the source repository). Secondary format
  write-ups surveyed (Wuffs README, crabz2 README, fileformats.org,
  Wikipedia) are either descriptions of an implementation, unlicensed/CC, or
  not specifications.

**Decision recorded for the parent**: cite the reference implementation as the
contract (the `bzip2-1.0.8` source distribution, permissively licensed) and
Tsai's sections as the descriptive companion. No `docs/specs/` file, no
`docs/specs/README.md` row. If the parent later wants a vendored spec text, the
only license-clean source is dsnet's binary document, which the no-binary rule
currently excludes; that would be a new decision, not this lane's.

### 0.2 Sources read or run (versions, licenses, fetch dates)

Fetched 2026-12-20 into `/tmp/bzip2-research-src` (deleted at lane close):

- **libbzip2/bzip2 1.0.8**, `https://sourceware.org/pub/bzip2/bzip2-1.0.8.tar.gz`,
  sha256 `ab5a03176ee106d3f0fa90e381da478ddae405918153cca248e682cd0c4a2269`,
  extracted `bzip2-1.0.8/`. License: bzip2-1.0.6-style BSD-4-Clause (SPDX
  `bzip2-1.0.6`; see `LICENSE`), permissive. Also fetched bzip2-1.0.2
  (sha256 `4b526a...`) to confirm the modern encoder already writes the
  randomized bit as 0 (`bzip2-1.0.2/compress.c:682-686`), and bzip2-0.1
  (sha256 `85f9ce...`), whose `LICENSE` is **GPLv2** — run only as an external
  stream generator to produce valid randomized-block inputs for verification;
  no code or data from it is vendored or committed.
- **dsnet/compress master**, `https://github.com/dsnet/compress/archive/refs/heads/master.tar.gz`,
  sha256 `9e2842d8c9707388441e39be0ee754b6c4bdbeaaa94f573298ef0ea27d8b732b`
  (repo BSD-3-Clause, `LICENSE.md`). The `bzip2/` package (decoder + writer)
  and `doc/bzip2-format.{pdf,docx}` were read.
- **bzip2 CLI 1.0.8** on PATH (`/run/current-system/sw/bin/bzip2`; also
  `/nix/store/88bv...-bzip2-1.0.8-bin/bin/bzip2`), `bzip2, a block-sorting file
  compressor. Version 1.0.8, 13-Jul-2019`; linked `libbz2.so.1` from the
  nixpkgs `bzip2-1.0.8` package. `nix eval nixpkgs#bzip2.version` → `"1.0.8"`.
- **python3 3.14.10** stdlib `bz2` (PSF license; oracle only, nothing
  vendored): `_bz2` links libbz2 1.0.8 (`BZ2_bzlibVersion` returns
  `"1.0.8, 13-Jul-2019"`). Used both through `bz2` and directly via
  `ctypes`/libbz2 for workFactor probes.
- **Go 1.27.4** stdlib `compress/bzip2` (BSD-3-Clause; local toolchain;
  `GOROOT=/nix/store/aaa80c8sj82cqbjr0k185w3d793fk97z-go-1.27.4/share/go`,
  files under `src/compress/bzip2/`: `bzip2.go`, `huffman.go`,
  `move_to_front.go`, `bit_reader.go`, `bzip2_test.go`, `testdata/`).
  Decoder only; there is no encoder in the Go standard library.
- **Zig 0.17.1** std: no bzip2 (`grep -ril bzip2` over
  `/nix/store/4y3l...-zig-0.17.1-complete/lib/zig/std/` returns 0 files). No
  in-tree codec, fixtures, or API precedent beyond the other codecs here.

Citation labels used below:

- `C:<file>:<lines>` — the bzip2 1.0.8 source tarball (`compress.c`,
  `decompress.c`, `blocksort.c`, `huffman.c`, `bzlib.c`,
  `bzlib_private.h`, `crctable.c`, `randtable.c`, `bzip2.c`, `Makefile`).
- `T §x.y` — Joe Tsai, "Bzip2: Format Specification" (2016-03-17), sections:
  `§2.1` bit packing, `§2.2` stream format, `§2.2.1` BlockData (`§2.2.1.1`
  RLE1, `§2.2.1.2` BWT, `§2.2.1.3` MTF, `§2.2.1.4` RLE2, `§2.2.1.5` HUFF),
  `§2.2.2` StreamHeader, `§2.2.3` StreamBlock (`§2.2.3.1` BlockHeader,
  `§2.2.3.2` BlockTrees — `§2.2.3.2.1` SymMap, `§2.2.3.2.2` Selectors,
  `§2.2.3.2.3` Trees), `§2.2.4` StreamFooter, Appendix A (worked example),
  Appendix B (degenerate Huffman trees).
- `Go:<file>:<line>` — Go 1.27.4 `src/compress/bzip2/`.
- `D:<file>:<line>` — dsnet/compress `bzip2/` (reader.go, rle1.go, etc.).

### 0.3 Verified CLI / oracle behavior (every line run here)

Reference version and byte identity:

- `bzip2 -<1..9> -c` on `hello world` emits a 48-byte stream starting
  `42 5a 68 <31..39>` (`"BZh"` + level digit); default `bzip2 -c` emits `BZh9`
  (CLI default blockSize100k = 9, `C:bzip2.c:1797`; workFactor 30,
  `C:bzip2.c:1802`).
- Levels 1-9: `bzip2 -<l> -c` and `bz2.compress(data, l)` (CPython/libbz2
  1.0.8) are **byte-identical on 90/90 rows** (10 shapes × 9 levels: empty,
  1 byte, `hello world\n`, text, random 64K, zeros 100K, mixed runs,
  99,981-byte boundary, 180 KB mixed, random 700K), plus a 250 KB random
  multi-block stream at levels 1/2/3/9 (4/4 identical); `bzip2 -c` on stdin
  equals `bzip2 -c FILE`.
- Determinism: 3 repeated CLI runs identical; libbzip2 one-shot with
  `workFactor` 1, 5, 30, 100, 250 identical on mixed/periodic data; file vs
  stdin identical.
- Empty input: `bzip2 -9 -c` and `bz2.compress(b"")` both emit the 14-byte
  empty stream `42 5a 68 39 17 72 45 38 50 90 00 00 00 00` (`BZh9` + end magic
  + combined CRC 0). `bz2.compress` rejects compresslevel 0 and 10 with
  `ValueError: compresslevel must be between 1 and 9`.
- Multi-block: level-1 125 KB input (no 4-runs) is 2 blocks; stored block CRCs
  `0x1ed863b5`, `0xb9882fd1`; combined CRC `0x8438e8bb` = fold of the two;
  block 0 decodes to exactly 99,981 = 100,000 − 19 bytes (the encoder's
  `nblockMAX`, `C:bzlib.c:194`); level-1 250 KB random is 3 blocks; level-2 is
  2; level-3+ 1.

Decompression verdicts (the divergence matrix; see T-rows for the decisions):

| input | CLI 1.0.8 (`bzip2 -dc`, `-t`) | python `bz2` | Go `compress/bzip2` | dsnet |
|---|---|---|---|---|
| valid single stream | ok | ok | ok | ok |
| concatenated valid streams (`s+s`) | ok, decodes both | `bz2.decompress` decodes both; `BZ2Decompressor` stops at 1, `unused_data` = rest | ok, walks both (bzip2.go:200-231) | ok, walks both (reader.go:86-124; `EmptyOutput9S`) |
| trailing `XYZ` or `\0` | **rc 0**, warns `trailing garbage after EOF ignored` | `bz2.decompress` silently ignores; `BZ2Decompressor` leaves `unused_data` | error: `bad magic value in continuation file` (`XYZ`); `unexpected EOF` (`\0`) | `Fuzz2` corrupted (`3030`), `Fuzz1` unexpected EOF (`30`) |
| trailing `B` / `BZ` / `BZh9` (valid header prefix, truncated) | rc 2, `Compressed file ends unexpectedly` | `bz2.decompress` `ValueError: Compressed data ended before the end-of-stream marker` | `unexpected EOF` | `Fuzz1` unexpected EOF |
| zero-byte input | rc 2, `Compressed file ends unexpectedly` | `bz2.decompress(b"")` returns **`b""`** (CPython's `while data:` loop); `BZ2File` raises `EOFError` | `unexpected EOF` | `EmptyString` IsUnexpectedEOF |
| valid empty stream (`BZh9`+footer+0) | ok, empty | ok, empty | ok, empty | `EmptyOutput` ok, consumes 14 B |
| bad block CRC / combined CRC | rc 2, `Data integrity error when decompressing`; `-t`: `data integrity (CRC) error in data` | `OSError: Invalid data stream` | `bzip2 data invalid: block checksum mismatch` / `file checksum mismatch` | `mismatching block checksum` / `mismatching stream checksum` |
| sequential bit flip in block magic/end magic/data | rc 2, **same `Data integrity error`** (BZ_DATA_ERROR conflation) | `OSError: Invalid data stream` | `bad magic value found` (magic), CRC error (data) | corrupted |
| bad header magic/version/level (`BZX9`, `BZh0`, `bzh9`) | rc 2, `is not a bzip2 file` | `OSError: Invalid data stream` | `bad magic value` / `non-Huffman entropy encoding` / `invalid compression level` | `InvalidStreamMagic`/`InvalidVersion`/`InvalidLevel` |
| header only (`BZh`, `BZh9`) or truncation mid-block/mid-footer | rc 2, `Compressed file ends unexpectedly` | `ValueError: ... ended before the end-of-stream marker` | `unexpected EOF` | `Truncated1..10` IsUnexpectedEOF |
| `BZh9` + 8 zero bytes (bad block magic immediately) | rc 2, `Data integrity error` | `OSError: Invalid data stream` | `bad magic value found` | corrupted |
| nonzero padding bits after combined CRC | **ok** (accepted) | ok | ok | `JunkPadding` ok (reader_test.go:388-398) |
| randomized bit = 1 on an ordinary stream | rc 2, `Data integrity error` (CRC after the mask) | `OSError` | `deprecated randomized files` | `DeprecatedRandomization` deprecated |
| real randomized stream (bzip2-0.1 `--repetitive-fast`, 3 vectors) | **ok, byte-exact original** | **ok, byte-exact original** | error `deprecated randomized files` | rejected (reader.go:168-170) |

## 1. Format summary

bzip2 is a block-sorting compressor: per block, RLE1 → BWT → MTF → RLE2 →
Huffman. The container is a stream header, zero or more blocks, and a stream
footer. Unlike DEFLATE, bits are packed **most-significant bit first**
(`C:compress.c:72-78`, `C:decompress.c:43-65`; `T §2.1`): integers are written
with their high bit first, and every field after the 4-byte stream header may
start at any bit offset (`T §2.2`: "none of the fields within a StreamBlock or
StreamFooter are necessarily byte-aligned").

### 1.1 Stream header (`T §2.2.2`)

Four bytes, always byte-aligned: `'B' 'Z' 'h'` (0x42 0x5a 0x68) then a level
digit `'1'`..`'9'` (`C:compress.c:621-628`; `C:decompress.c:197-209`; header
constants `C:bzlib_private.h:108-111`). The digit `L` is the BWT block capacity
in units of 100,000 symbols: `blockSize100k` = `L`, and the encoder's block
buffer is `100000*L` bytes (`C:bzlib.c:176-194`), with the decoder's symbol
cap `nblockMAX = 100000*L` (`C:decompress.c:358`). Version `'0'` is bzip1
(arithmetic coding), rejected by every reference (`C:decompress.c:203-204`
expects `'h'`; dsnet names it deprecated). Any of the three bytes wrong is
`BZ_DATA_ERROR_MAGIC` in libbzip2 (`C:decompress.c:197-209`).

### 1.2 Stream body and magics (`T §2.2`, `§2.2.3`, `§2.2.4`)

After the header the stream is read as a bit stream. At each block boundary
the decoder reads a 48-bit magic (`GET_UCHAR` × 6, MSB-first, bit-aligned):

- `0x314159265359` — start of a block (`C:decompress.c:222-235`;
  `C:compress.c:632-634`; bytes `31 41 59 26 53 59` when aligned; pi's BCD).
- `0x177245385090` — end of stream (`C:decompress.c:224,588-599`;
  `C:compress.c:659-661`; sqrt(pi)'s BCD).
- anything else — `BZ_DATA_ERROR` (`C:decompress.c:225` for the first byte,
  `C:decompress.c:591-599` for the rest of the end magic).

A stream with **zero blocks** is valid: header, end magic, combined CRC 0
(14 bytes; verified, §0.3). After the end magic comes a 32-bit combined CRC,
big-endian bit order (`C:decompress.c:601-609`; `C:compress.c:662`), then
0-7 padding bits to the next byte boundary (`C:compress.c:46-54,665`; `T
§2.2.4`).

### 1.3 Block header (`T §2.2.3.1`)

Immediately after the block magic:

| field | bits | meaning / rules |
|---|---|---|
| BlockCRC | 32 | CRC-32/BZIP2 of the block's **uncompressed** bytes (after RLE1 expansion, before RLE1 encoding), big-endian bit order (`C:decompress.c:241-249`; `C:bzlib.c:216-222`, `266-267`; `C:compress.c:637`) |
| Randomized | 1 | 0 = no randomization (always written by 1.0.8, `C:compress.c:639-648`); 1 = XOR the inverse-BWT byte stream with the `BZ2_rNums[512]` mask before RLE1 (`C:bzlib_private.h:129-149`; `C:bzlib.c:540-587,710-757`; `C:randtable.c:26`) |
| OrigPtr | 24 | origin pointer into the sorted BWT matrix, big-endian; must be `< nblock` (`C:decompress.c:253-264,497-498`) |

`origPtr` is checked twice in libbzip2: an early loose check `origPtr >
10 + 100000*blockSize100k` → `BZ_DATA_ERROR` (`C:decompress.c:263-264`), and
the real check `origPtr >= nblock` after the EOB symbol (`C:decompress.c:497-498`).
A block whose EOB comes immediately has `nblock == 0`, so `origPtr >= 0`
always fails (`C:decompress.c:497`; dsnet `EmptyBlock` fixture expects
corrupted).

### 1.4 Block trees (`T §2.2.3.2`)

- **Symbol map** (`§2.2.3.2.1`): 16 bits `inUse16` (MSB first; bit i covers
  bytes `16i..16i+15`), then for every set bit a 16-bit sub-bitmap (bit j =
  byte `16i+j` used). `nInUse` is the count of set bits, collected in
  ascending byte order; `nInUse == 0` is `BZ_DATA_ERROR`
  (`C:decompress.c:266-284`; encoder `C:compress.c:494-515`). The MTF alphabet
  is `nInUse` symbols; the coding alphabet is `alphaSize = nInUse + 2`
  (`C:decompress.c:284`), `BZ_MAX_ALPHA_SIZE = 258`
  (`C:bzlib_private.h:115`).
- **nGroups** (`§2.2.3.2`): 3 bits; 2..6 required (`C:decompress.c:287-288`;
  `BZ_N_GROUPS = 6`, `C:bzlib_private.h:121`). All trees must be defined; an
  unused tree is legal (`T §2.2.3.2`; dsnet `MaxTrees`/`SuboptimalTrees`).
- **nSelectors**: 15 bits; ≥1 required (`C:decompress.c:289-290`). libbzip2
  reads all `nSelectors` unary codes but stores/uses only the first
  `BZ_MAX_SELECTORS = 2 + 900000/50 = 18002` and clamps `nSelectors` to that
  (`C:decompress.c:291-306`; `C:bzlib_private.h:125`). Go reads up to 32767
  selectors (`Go:bzip2.go:278-297`).
- **Selectors** (`§2.2.3.2.2`): each selector is a move-to-front index of the
  tree number, unary coded as `j` one bits then a zero (`j + 1` bits), with
  `j < nGroups` enforced (`C:decompress.c:291-304`). The list is then
  inverse-MTF decoded over `0..nGroups-1` (`C:decompress.c:308-320`; encoder
  MTF `C:compress.c:461-478`, write `C:compress.c:521-524`). A selector list
  that runs out before the EOB is `BZ_DATA_ERROR` (`C:decompress.c:76-79`).
  Extra selectors are ignored.
- **Code-length tables** (`§2.2.3.2.3`): for each tree `t` in `0..nGroups-1`,
  a 5-bit initial `curr`, then for each of the `alphaSize` symbols a
  zero-terminated delta sequence: bit 1 then bit 0 (`10`) increments `curr`,
  bit 1 then bit 1 (`11`) decrements `curr`; bit 0 ends the symbol. `curr`
  must stay in 1..20 (`C:decompress.c:322-335`; encoder
  `C:compress.c:528-539`). The decoder accepts up to 20 because pre-1.0.3
  encoders emitted up to 20 (`C:huffman.c:136-140`; `C:decompress.c:91,327`);
  1.0.3+ encoders cap at 17 (`C:huffman.c:125-140`, `C:compress.c:447-451,488`).
- **Canonical codes**: symbols with the same length are ordered by symbol
  value; `BZ2_hbAssignCodes` assigns the encoder codes by length then symbol
  (`C:huffman.c:152-166`), and the decoder builds `limit`/`base`/`perm`
  tables with `BZ2_hbCreateDecodeTables` (`C:huffman.c:170-200`) and decodes
  with `GET_MTF_VAL` (`C:decompress.c:74-102`). The reference does **not**
  check that the length multiset is a complete prefix code: an incomplete or
  oversubscribed tree is decoded by the same tables and only errors when a
  bit pattern lands outside `zvec - base[zn] in [0, 258)` or the code extends
  past 20 bits (`C:decompress.c:91-100`). `T §2.2.3.2.3` states the
  completeness condition and warns that the C does not enforce it; dsnet
  ports the C table builder to reproduce its degenerate behavior (Appendix B,
  `D:prefix.go:183+`), and Go's tree builder tolerates superfluous levels
  ("bug ... observed in the wild", `Go:huffman.go:175-207`).

### 1.5 Symbol stream: selectors, MTF, RLE2 (`T §2.2.1.3`, `§2.2.1.4`, `§2.2.1.5`)

Huffman-coded symbols are decoded in groups of `BZ_G_SIZE = 50`, using the
selector for group `groupNo` (`C:decompress.c:74-102`; `BZ_G_SIZE = 50`,
`C:bzlib_private.h:122`). The coding alphabet is `0..nInUse+1`:

- `0` = RUNA, `1` = RUNB (`C:bzlib_private.h:118-119`);
- `2..nInUse` = MTF index `symbol - 1` (`1..nInUse-1`);
- `nInUse + 1` = EOB (`C:decompress.c:357`; encoder `C:compress.c:155,228`).

A run of MTF-index-0 symbols is encoded by the binary numerals of `count - 1`
with RUNA = bit 0 and RUNB = bit 1, least-significant symbol first; the
decoder accumulates `es = -1, N = 1`, adds `1*N` on RUNA or `2*N` on RUNB,
doubles `N`, then `es++` gives the zero-run length (`C:decompress.c:385-404`;
encoder flush `C:compress.c:174-188,212-226`; `T §2.2.1.4`). `N >= 2*1024*1024`
is `BZ_DATA_ERROR` (`C:decompress.c:390-396`). A run expands to `es` copies of
the current front-of-MTF symbol without moving the MTF list; a non-run symbol
`>= 2` is MTF-decoded at index `symbol - 1` and moves that symbol to the front
(`C:decompress.c:405-490`; Go `Go:bzip2.go:377-427`). Every emitted BWT symbol
increments the block count, which must stay `< nblockMAX` = 100000*level
(`C:decompress.c:408-427`); exceeding it is `BZ_DATA_ERROR`. EOB ends the
block's symbol stream. The byte values are the used bytes in ascending order
(the initial MTF list is `seqToUnseq[0..nInUse-1]`; `C:decompress.c:27-36`,
`C:decompress.c:364-376`; Go initializes its MTF list with the sorted used bytes,
`Go:bzip2.go:301-309`).

### 1.6 Inverse BWT (`T §2.2.1.2`, `§2.2.3.1`)

The decoded symbol stream of length `nblock` is the last column of the sorted
cyclic-rotation matrix; `origPtr` is the row of the original block. libbzip2
builds `unzftab` per byte, cumulative `cftab[257]`, and in-place links in
`tt[0..nblock-1]` (low 8 bits = byte, upper 24 bits = next index):
for `i` in `0..nblock-1`: `uc = tt[i] & 0xff; tt[cftab[uc]] |= i << 8;
cftab[uc]++`, then starts at `tPos = tt[origPtr] >> 8` and walks the chain
(`C:decompress.c:500-522,565-580`; `C:bzlib_private.h:444-449`). Defensive
checks: `unzftab[i] in [0,nblock]`, `cftab[i] in [0,nblock]`, `cftab`
non-descending (`C:decompress.c:501-522`), and the walk checks
`tPos < 100000*blockSize100k` (`C:bzlib_private.h:444-449`). The chain is a
permutation over `0..nblock-1` for any `origPtr < nblock`; a non-bijective
hand-built BWT can still decode (the reference accepts dsnet's
`NonReversibleBWT` fixture, reader_test.go:830-849). The small-memory decoder
saves half the memory with 16-bit `ll16` plus 4-bit `ll4` (`C:decompress.c:530-561`;
`C:bzlib_private.h:458-480`), at the cost of speed.

### 1.7 RLE1 expansion (`T §2.2.1.1`)

The inverse-BWT output (after applying the randomized mask if the block's flag
is 1) is RLE1-encoded *input*, expanded as it is emitted:

- Runs of 1..3 identical bytes are literal.
- Any **4** identical consecutive bytes `b` are followed by one count byte
  `c`; the decoder emits `4 + c` copies of `b` (`4..259`; `c = 0` is the
  mandatory marker for an exactly-4 run). A block ending after 4 equal bytes
  with no count byte is invalid ("missing terminating run-length repeater",
  `D:rle1.go:73-101`, `D:rle1_test.go:102-106`; `C:bzlib.c:536-682,706-804`).
- Encoder 1.0.8 never emits `c > 251`: `state_in_len` is capped at 255, so a
  run of 255 becomes `4 + 251`, and a run of 256 is split (`C:bzlib.c:260-284`,
  `216-247`). The decoder must accept the full 0..255 count (`T §2.2.1.1`;
  dsnet tests `aaaa\xff` = 259 copies).
- libbzip2's fast decoder implements the run scan as a state machine with
  `nblock_used` counting consumed BWT symbols; a run overrun is
  `nblock_used > save_nblock+1` → `BZ_DATA_ERROR` (`C:bzlib.c:557-561`,
  `633-634`, `779-780`).

RLE1 expansion means a block's decoded size is not bounded by its 100k*level
symbol capacity: the worst case is `(4+255)/5` bytes per BWT symbol =
`259/5 * 100000*level`, i.e. **46,620,000 bytes at level 9** (derived from
`C:decompress.c:358` and the 259 cap; no 64-bit stream carries a total size).
The reference streams output lazily through the RLE1 state machine, so it
never buffers that expansion.

### 1.8 Block CRCs, combined CRC, footer, padding

- After the last RLE1 byte of a block, the calculated CRC-32/BZIP2 is compared
  with the stored BlockCRC; mismatch is `BZ_DATA_ERROR` (`C:bzlib.c:824-831`).
- Combined CRC: initialized 0 for the stream; after each block
  `combined = rotl32(combined, 1) ^ blockCRC` (`C:bzlib.c:832-835`;
  `C:compress.c:606-608`; `T §2.2.4` example
  `ComputeStreamCRC([0x12345678, 0xdeadcafe]) = 0xfac5660e`, verified here).
- Footer: 48-bit end magic, 32-bit stored combined CRC, comparison
  (`C:decompress.c:601-612`; `C:bzlib.c:843-849`). Mismatch is `BZ_DATA_ERROR`.
- Padding: 0..7 bits after the combined CRC to the next byte boundary. The
  decoder **ignores their value** — libbzip2 returns `BZ_STREAM_END`
  immediately after the 32-bit CRC (`C:decompress.c:611-612`) and the CLI
  accepts a stream with a set padding bit (verified); `T §2.2.4` says they
  need not be zero; Go discards them (`Go:bzip2.go:201-206`); dsnet accepts
  `JunkPadding`. The encoder writes zeros (`C:compress.c:46-54`, `bsFinishWrite`).

### 1.9 File grammar, concatenation, trailing bytes (`T §2.2`)

A bzip2 **file** is one or more streams (`BZipFile := BZipStream+`, `T §2.2`);
the decompressed output is the concatenation. All references accept
concatenated streams (`C:bzip2.c:452-480` via `BZ2_bzReadGetUnused`, Go
`Go:bzip2.go:200-231`, dsnet `D:reader.go:86-124`, CPython `bz2.decompress`
loops). Their policies for bytes after a complete stream disagree (table in
§0.3; T4 below): libbzip2's CLI decodes another stream if the next bytes begin
a valid header and otherwise warns `trailing garbage after EOF ignored` with
exit 0 (except a prefix of a header, which is `BZ_UNEXPECTED_EOF`, exit 2;
`C:bzip2.c:534-542`); Go/dsnet fail on any trailing byte; CPython's one-shot
ignores trailing bytes that fail to start a stream but raises on a truncated
header prefix.

## 2. Requirements matrix

bzip2 has no standards-body MUST language. The rows below state what
libbzip2 1.0.8 accepts or rejects — the de facto conformance contract — and
cite the exact source site (`C:`) plus Tsai where a section exists (`T §`).
The two divergent points (randomized blocks, degenerate Huffman tables) are
marked and developed in §3/§10.

### 2.1 A conformant bzip2 decoder

| # | requirement | cite |
|---|---|---|
| D1 | Stream header: `'B' 'Z' 'h'` then level `'1'`..`'9'`; any other magic/version/level is an error (`BZ_DATA_ERROR_MAGIC`) | `C:decompress.c:197-209`; `T §2.2.2` |
| D2 | Bits are MSB-first; 48-bit magics and all fields after the 4-byte header are read at arbitrary bit offsets; no byte alignment until stream end | `C:compress.c:72-78`; `C:decompress.c:43-65`; `T §2.1`, `§2.2` |
| D3 | Stream = header, zero or more blocks, end marker; after header read 48-bit magic: `0x314159265359` block, `0x177245385090` end, anything else error | `C:decompress.c:222-235,588-599`; `T §2.2` |
| D4 | Block CRC is 32 bits big-endian after block magic; it is CRC-32/BZIP2 over the block's decoded bytes; mismatch → error | `C:decompress.c:241-249`; `C:bzlib.c:824-831`; `T §2.2.3.1` |
| D5 | Randomized bit: 0 = no mask; 1 = XOR each inverse-BWT byte with the `BZ2_rNums[512]` mask before RLE1; mask state is per block (`rNToGo=0, rTPos=0`), exact schedule is `BZ_RAND_UPD_MASK` then `^= (rNToGo == 1)`; decoder must accept both (T2) | `C:bzlib_private.h:129-149`; `C:randtable.c:26`; `C:bzlib.c:540-587,710-757`; `C:decompress.c:555-558,574-577`; `T §2.2.3.1` (does not cover flag 1) |
| D6 | OrigPtr: 24 bits big-endian; reject if `> 10 + 100000*level` early and if `>= nblock` after EOB (so an empty block with EOB first is invalid) | `C:decompress.c:253-264,497-498`; `T §2.2.3.1` |
| D7 | Symbol map: 16-bit group bitmap then 16-bit sub-bitmaps for each set group; collect used bytes ascending; `nInUse >= 1`; `alphaSize = nInUse + 2` | `C:decompress.c:266-284`; `C:compress.c:494-515`; `T §2.2.3.2.1` |
| D8 | nGroups 3 bits, must be 2..6 | `C:decompress.c:287-288`; `C:bzlib_private.h:121`; `T §2.2.3.2` |
| D9 | nSelectors 15 bits, must be ≥1; extra selectors beyond `BZ_MAX_SELECTORS` (18002) are read, ignored and clamped (accept, do not reject) | `C:decompress.c:289-306`; `C:bzlib_private.h:125`; `T §2.2.3.2` |
| D10 | Each selector is unary MTF (`j` ones then 0), `j < nGroups`; inverse-MTF over `0..nGroups-1`; running out of selectors while decoding a group is an error | `C:decompress.c:291-320,76-79`; `C:compress.c:461-478,521-524`; `T §2.2.3.2.2` |
| D11 | For each tree: 5-bit initial length, then per symbol a zero-terminated delta (`10` = +1, `11` = −1); current length must stay in 1..20; decoder accepts lengths up to 20 (encoder caps at 17) | `C:decompress.c:322-335,91`; `C:compress.c:528-539`; `C:huffman.c:125-140`; `T §2.2.3.2.3` |
| D12 | Canonical decode tables built with the reference `limit`/`base`/`perm` construction; equal lengths ordered by ascending symbol; code >20 bits → error; degenerate/incomplete trees follow the C (T3) | `C:huffman.c:152-200`; `C:decompress.c:74-102,337-353`; `T §2.2.3.2.3`, Appendix B |
| D13 | Huffman symbols are consumed in groups of 50 per selector; selector index advances when a group's 50 symbols are consumed | `C:decompress.c:74-102`; `C:bzlib_private.h:122`; `T §2.2.1.5` |
| D14 | Symbol alphabet: 0=RUNA, 1=RUNB, 2..nInUse = MTF index `symbol-1`, `nInUse+1` = EOB; EOB ends the block | `C:decompress.c:357,381-383,425-490`; `C:compress.c:155,228` |
| D15 | RLE2 runs: accumulate `es=-1, N=1`; RUNA adds `1*N`, RUNB `2*N`; `N*=2`; `es++`; reject `N >= 2*1024*1024`; emit `es` copies of the MTF front symbol; non-run `>=2` does MTF decode at `symbol-1` and moves to front | `C:decompress.c:385-490`; `C:compress.c:174-226`; `T §2.2.1.3`, `§2.2.1.4` |
| D16 | Block symbol count must stay `< 100000*level`; writing past it is an error; EOB terminates without consuming a selector group | `C:decompress.c:358,408-427,429-490`; `T §2.2.2`, `§2.2.1.4` |
| D17 | Inverse BWT: `unzftab`, cumulative `cftab[257]`, link table `tt[i]` (byte low 8, next index high 24), start `tt[origPtr] >> 8`, walk `nblock` bytes; bound `tPos` to the block and reject bad `unzftab`/`cftab`; reference accepts non-reversible chains that stay in range | `C:decompress.c:500-522,565-580`; `C:bzlib_private.h:444-449`; `T §2.2.1.2`; `D:reader_test.go:830-849` |
| D18 | RLE1 expand: runs 1..3 literal; 4 identical bytes then count byte `c` (0..255) → `4+c` copies (4..259); a run ending at the block without a count is an error; run overrun error | `C:bzlib.c:536-682,706-804`; `D:rle1.go:73-101`; `T §2.2.1.1` |
| D19 | After RLE1 expansion, verify BlockCRC; on match fold combined CRC `rotl32(combined,1) ^ blockCRC`; mismatch → error | `C:bzlib.c:824-836`; `C:compress.c:606-608`; `T §2.2.3.1`, `§2.2.4` |
| D20 | Footer: read end magic `0x177245385090`, 32-bit stored combined CRC; compare with computed; mismatch → error; stream ends there | `C:decompress.c:588-612`; `C:bzlib.c:843-849`; `T §2.2.4` |
| D21 | Trailing 0..7 padding bits after combined CRC are ignored on decode (nonzero accepted); they are not part of the stream | `C:decompress.c:601-612`; `T §2.2.4`; `D:reader_test.go:388-398`; verified |
| D22 | A file is one or more concatenated streams (`BZipStream+`); stream boundary is the byte boundary after the footer; concatenation policy for our API is T4 | `T §2.2`; `C:bzip2.c:452-480`; `Go:bzip2.go:200-231`; `D:reader.go:86-124` |
| D23 | Empty stream is valid: 4-byte header + end magic + combined CRC 0 (14 bytes); zero-byte input is not a stream (T5) | verified CLI/Python/Go; `D:reader_test.go:36-52`; `C:decompress.c:588-612` |
| D24 | Truncation at any point (header, block header, trees, symbol stream, footer) is an error (`BZ_UNEXPECTED_EOF` at the I/O layer; Go `io.ErrUnexpectedEOF`); a streaming reader may have served earlier bytes before the error (the gzip README contract), and a one-shot target is unspecified after an error — no error-free completion | `C:bzip2.c:529-530,620-623`; `C:bzlib.c:1204-1206`; `Go:bit_reader.go:38-45`; `D:reader_test.go:84-156` |
| D25 | Every value decoded from the stream is bounds-checked: nInUse ≤256, nGroups 2..6, code lengths 1..20, nblock ≤100000*level, run count guard, selector range, origPtr, table indices, BWT pointer. Amplification: a level-9 block can expand to 46,620,000 bytes (259/5 × 900,000); streams have no total size | `C:decompress.c:263-264,283,288,290,297,327,396,410,417,427,497-522`; `C:bzlib_private.h:115-125`; derived from `C:bzlib.c:536-682` |
| D26 | Streaming decoder must be block-buffered for entropy/BWT (cannot emit a block until EOB + inverse BWT tables built) but may stream RLE1 expansion lazily; no full 46 MB expansion buffer is required | `C:bzlib.c:808-840` (decode block then output state); `C:decompress.c:524-580` |
| D27 | No heap allocation is required for decoding: the reference's level-9 state is `DState` 64,144 B + `tt` 3,600,000 B = 3,664,144 B (fast mode); small mode is 900,000×2 + 450,000×1 + `DState` | measured by compiling `bzlib_private.h`; `C:decompress.c:211-220`; `C:bzlib.c:870-873` |
| D28 | `bzip2 -t`/CLI and library report malformed block/end magic as `BZ_DATA_ERROR` (same class as CRC), not `BZ_DATA_ERROR_MAGIC`; our decoder should distinguish (`BadBlockMagic`) while preserving the verdicts | `C:decompress.c:224-225,591-599`; `C:bzip2.c:525-542`; T7 |

### 2.2 A conformant bzip2 encoder (the libbzip2 1.0.8 pipeline)

| # | requirement | cite |
|---|---|---|
| E1 | Header `BZh` + ('0' + level), level 1..9; block size `n = 100000*level`; encoder's RLE1 block buffer flush threshold `nblockMAX = 100000*level - 19` | `C:compress.c:621-628`; `C:bzlib.c:176-194`; `T §2.2.2` |
| E2 | RLE1 encode: runs 1..3 literal; runs ≥4 = 4 bytes + count byte `len-4`; cap run accumulation at 255 (count ≤251); flush pending run at block end/finish; block flush when `nblock >= nblockMAX` before consuming more input (pending run state carries as the reference does) | `C:bzlib.c:216-247,260-284,288-329,382-398`; `T §2.2.1.1` |
| E3 | Block CRC over the original input bytes of the block (before RLE1), finalized per block; write 32-bit big-endian; combined CRC fold `rotl1 ^ blockCRC`; write big-endian after end magic | `C:bzlib.c:216-222,267`; `C:compress.c:83-89,606-608,637,662`; `T §2.2.3.1`, `§2.2.4` |
| E4 | BWT over cyclic rotations of the RLE1 block (no sentinel); emit `origPtr` = row of rotation starting at 0, 24 bits; equal-rotation tie order is descending start position (T9) | `C:blocksort.c:1031-1089`; `T §2.2.1.2`, `§2.2.3.1`; verified |
| E5 | Symbol map: write inUse16 then each used group's 16-bit submap, ascending | `C:compress.c:494-515`; `T §2.2.3.2.1` |
| E6 | MTF/RLE2: map used bytes ascending to 0..nInUse-1; MTF; runs of MTF index 0 encoded as RUNA/RUNB of `count-1` bits LSB-first; non-run MTF index `j≥1` emitted as symbol `j+1`; append EOB `nInUse+1` | `C:compress.c:120-231`; `T §2.2.1.3`, `§2.2.1.4` |
| E7 | nGroups heuristic: nMTF <200→2, <600→3, <1200→4, <2400→5, else 6; initial partition by cumulative frequency; 4 iterations of 50-symbol group tree selection (lowest cost, ties lowest tree index), frequency accumulation, `BZ2_hbMakeCodeLengths(..., maxLen=17)` | `C:compress.c:266-452`; `C:huffman.c:63-148`; `T §2.2.1.5` |
| E8 | Canonical code assignment (`BZ2_hbAssignCodes`), max 17 bits; codes up to 17 bits need ≥17 bits storage | `C:huffman.c:152-166`; `C:compress.c:488`; `T §2.2.1.5` |
| E9 | Block trees serialization: nGroups 3 bits, nSelectors 15 bits, selector list MTF unary (`j` ones then 0), then per tree 5-bit initial length plus per-symbol `10`/`11`/`0` deltas; then data symbols in 50-symbol selector groups (EOB included) | `C:compress.c:517-598`; `T §2.2.3.2.2`, `§2.2.3.2.3` |
| E10 | Bit writer MSB-first; finish flushes remaining bits and pads to byte boundary with zeros | `C:compress.c:37-78`; `T §2.1`, `§2.2.4` |
| E11 | Empty input emits header + end magic + combined CRC 0 only (14 bytes at any level) | `C:compress.c:621-666`; verified |
| E12 | Randomized bit is always written 0 by the modern encoder | `C:compress.c:639-648`, `:648`; `T §2.2.3.1` |
| E13 | Whole pipeline is deterministic for (input, level): integer-only, workFactor only chooses mainSort vs fallbackSort and the result is the same | `C:blocksort.c:1056-1080`; verified 90/90 + workFactor 1..250 |
| E14 | No stored/raw block mode: incompressible data expands slightly (measured: 64 KiB random → +647 B; 1 B → 37 B; empty → 14 B); `maxCompressedLength` must bound RLE1 5/4 expansion, 17-bit Huffman cap, per-block headers | measured; `C:huffman.c:136-140`; `C:compress.c:447-451` |

## 3. CRC-32/BZIP2

Parameters (verified by implementing the table from `C:crctable.c:31+` and
checking against the reference streams):

- width 32, polynomial `0x04C11DB7` (normal, non-reflected), init
  `0xFFFFFFFF`, refin `false`, refout `false`, xorout `0xFFFFFFFF`.
- check value on `"123456789"` = **`0xFC891918`** (verified).
- The reference kernel is a 256-entry MSB-first table: `crc = (crc << 8) ^
  table[((crc >> 24) ^ byte) & 0xFF]`, init/xorout as above
  (`C:bzlib_private.h:153-172`; `C:crctable.c:31-...`).
- Tsai's `ComputeBlockCRC` (`T §2.2.3.1`) is the same function expressed as
  bit-reverse every input byte, run gzip's reflected CRC-32, bit-reverse the
  32-bit result. Verified identical on `"Hello, world!"` = `0x8e9a7706` and on
  a real CLI stream: `"hello world"` stored BlockCRC bytes `44 f7 13 78` =
  `0x44f71378` = CRC-32/BZIP2(`"hello world"`).
- Block CRC covers the block's uncompressed bytes (including RLE1 repeats),
  `C:bzlib.c:216-222,267` (encoder) and `C:bzlib.c:824-831` (decoder).
- Combined CRC = fold over block CRCs `rotl32(combined,1) ^ blockCRC` starting
  at 0; big-endian stored after the end magic. Verified on the 2-block level-1
  stream (block CRCs `0x1ed863b5`, `0xb9882fd1` → `0x8438e8bb`) and on Tsai's
  worked example (`0xfac5660e`).
- Zig std has no CRC-32/BZIP2 name: `std.hash.crc.Crc32` is the reflected
  ISO-HDLC (gzip) function, a different parameterization. bzip2 needs its own
  kernel; bzip2 is its only user, so it belongs in `src/bzip2/crc32.zig`, not
  `src/internal/`. A per-byte MSB table mirrors `crctable.c`; slice-by-8/16 or
  a reflected-form bit-reversal trick are the speed levers, but bzip2's decode
  is ~100s MB/s and the CRC is not the bottleneck like gzip's is.

## 4. Encoding algorithm and byte-parity feasibility

### 4.1 The libbzip2 1.0.8 pipeline

1. **RLE1** (`C:bzlib.c:216-284`): the input stream is run-length encoded into
   the block buffer `block[0..nblock-1]` (flush runs of 4..255 as 4+count; cap
   at 255; a pending run lives in `state_in_ch`/`state_in_len` across input
   chunks). CRC is updated over every original input byte as it arrives.
2. **Block sort / BWT** (`C:blocksort.c`): `BZ2_blockSort` produces `ptr` (the
   sorted order of cyclic rotations) and `origPtr`. For `nblock < 10000` it
   uses `fallbackSort` (`C:blocksort.c:1044-1045,212-329`); otherwise
   `mainSort` (`C:blocksort.c:751-...`) with a work budget
   `nblock * ((workFactor-1)/3)` (`C:blocksort.c:1056-1068`), falling back to
   `fallbackSort` when the budget is exhausted (`C:blocksort.c:1075-1080`).
   Both produce the same BWT output and origPtr (`C:blocksort.c:1059-1061`);
   verified across workFactor 1..250. Equal rotations are ordered by
   **descending start position** (verified on periodic inputs: `origPtr =
   count-1` for `"ab"*k` and `"abc"*k`, for both small/fallback and
   large/mainSort paths, §0.3) — an ascending-tie BWT implementation would
   decode identically but emit a different `origPtr` and break byte parity.
3. **MTF/RLE2** (`C:compress.c:120-231`): `generateMTFValues` maps used
   bytes to ascending ranks, runs MTF, emits RUNA/RUNB for zero runs and
   `j+1` for non-zero MTF indices, appends EOB.
4. **Huffman tree optimization and selectors** (`C:compress.c:239-598`):
   `sendMTFValues` picks `nGroups` from nMTF thresholds (<200/600/1200/2400 →
   2/3/4/5/6), seeds trees by frequency partition, then runs 4 iterations
   (`BZ_N_ITERS`, `C:bzlib_private.h:123`) of: split the MTF symbols into
   50-symbol groups (`BZ_G_SIZE`), pick the cheapest tree per group (cost =
   sum of code lengths; ties pick the lowest tree index because
   `if (cost[t] < bc)` at `C:compress.c:399-401`), accumulate per-tree
   frequencies, rebuild each tree with `BZ2_hbMakeCodeLengths` (maxLen 17;
   `C:huffman.c:63-148`). Then MTF-encode the selectors
   (`C:compress.c:461-478`), assign canonical codes (`BZ2_hbAssignCodes`),
   and write the block trees and coded symbols (`C:compress.c:494-594`).
   `BZ2_hbMakeCodeLengths` is a deterministic heap Huffman with weights
   `(freq==0?1:freq)<<8`, `ADDWEIGHTS` = weight sum + max depth, and the
   length-limiting rescale `weight = (1 + weight/2) << 8` loop
   (`C:huffman.c:25-148`).
5. **Bit stream and footer** (`C:compress.c:602-667`): header on block 1,
   block magic, BlockCRC, rand bit 0, origPtr, trees/data, end magic,
   combined CRC, zero padding via `bsFinishWrite`.

### 4.2 Determinism and byte-parity feasibility

**Deterministic: yes.** Evidence: 3 repeated CLI runs identical; 90/90
CLI-vs-Python/libbz2 rows byte-identical across levels 1-9 on the 10 shapes
of §0.3 (incl. empty, random, runs, the 99,981-byte boundary) and 4/4 on a
250 KB multi-block stream; libbz2 one-shot with `workFactor` ∈
{1,5,30,100,250} identical on mixed/periodic data; file input equals stdin
input; all three libbzip2 samples round-trip and re-compress to the exact
`sample*.bz2` (`C:Makefile:56-70`, verified). The algorithm is integer-only
(32-bit `int` required by `bz_config_ok`, `C:bzlib.c:91-97`); no
platform-dependent branch affects the bytes.

**Byte-parity feasibility vs CLI levels 1-9: high.**
- All nine levels are the *same* algorithm; level only sets the block size
  `100000*L` and the flush threshold `100000*L - 19`. Once the encoder exists
  for one level, all nine are the same code parameterized by `L`.
- The emission heuristic (`sendMTFValues` + `hbMakeCodeLengths`) is a fixed
  4-iteration procedure, not a search over rates or a tunable quality tier,
  so porting it gives every level's exact bytes.
- Parity trap 1: BWT equal-rotation tie order (must be descending start
  position, §4.1; verified). Trap 2: `hbMakeCodeLengths`'s heap ordering and
  rescale arithmetic (`C:huffman.c:63-148`) must be ported exactly (including
  `freq==0 ? 1`, the `<<8` weights, the `DOWNHEAP`/`UPHEAP` comparisons).
  Trap 3: RLE1's block-flush accounting: `nblockMAX = 100000*L - 19`,
  pending-run state across block boundaries, `flush_RL` only on finish/flush
  (`C:bzlib.c:216-329,360-403`). Trap 4: selector tie breaks and the exact
  `nSelectors` count per block; and bit-packing order (MSB-first).
- Streaming vs one-shot: libbzip2's block boundaries depend only on the data
  and level (its input-copy loop consumes until `nblock >= nblockMAX`
  regardless of caller chunking, `C:bzlib.c:288-329`), so a `Writer` that
  does not force partial blocks produces the same bytes as the one-shot/CLI.

**Recommendation**: **byte-pin all levels 1-9** to `bzip2 -<level> -c` /
libbz2 1.0.8 (one-shot and `Writer`), default level 9 (CLI/Python default).
The oracle compares every row; no "class pin" fallback is needed. Keep the
encoder oracle's escape hatch: if a tie-order corner is found that we cannot
reproduce, record it as a documented divergence rather than silently losing
the pin.

### 4.3 Memory and time costs (measured against the reference)

Measured by compiling `bzlib_private.h` against a 64-bit host (`sizeof`):

- **Decoder (level 9)**: `DState` 64,144 B + `tt` 3,600,000 B = **3,664,144 B**
  (3.50 MiB) fast mode; small mode `900,000*2 + 450,001 ≈ 2.25 MB + DState`
  (`C:decompress.c:211-220`). `bzip2.txt` MEMORY MANAGEMENT formula:
  decompression `100k + 4 × block_size` (→ 3,700k at 900k); with `-s`,
  `100k + 2.5 × block_size` (→ 2,350k), decode speed halved.
- **Encoder (level 9)**: `arr1` 3,600,000 B + `arr2` 3,600,136 B + `ftab`
  262,148 B + `EState` 55,768 B = **7,518,052 B** (7.17 MiB); formula
  `8 × 100000 × L + 318,052` B (level 1: 1,118,052; level 9: 7,518,052).
  `bzip2.txt` formula: `400k + 8 × block_size` (→ 7,600k at 900k).
  `EState` includes `selector`/`selectorMtf` 36,004 B, `len`/`code`/`rfreq`
  ~13,932 B, `len_pack` 4,128 B, `mtfFreq` 1,032 B.
- **Time**: compression is dominated by block sorting (O(n log n)-ish mainSort
  with fallback O(n (log n)^2) for repetitive data; ~10:1 worst/average per
  `bzip2.txt` PERFORMANCE NOTES); decompression is dominated by the inverse
  BWT/RLE1 memory walk and cache misses (manual: performance largely
  determined by cache-miss service; small changes in miss rate give
  disproportionate gains). No hard numbers are claims here; the fleet run
  will measure.

## 5. API sketch proposal (for the parent's README)

Namespace under the barrel: `compress.bzip2` = exactly `{Reader, Writer,
encode, decode}` (the barrel rule, `src/root.zig`). Imports only `std` and
`fastmem` (plus relative imports within `src/bzip2/` and `src/internal/` if
shared machinery fits), no heap allocation.

### 5.1 Options and one-shot encode

```
bzip2.encode.Level = enum(u8) { @"1" = 1, ..., @"9" = 9 }   // or numeric 1..9
bzip2.encode.Options = struct { level: Level = .@"9" };     // .{} = level 9 (CLI/Python default)
bzip2.encode.maxCompressedLength(input_len: usize) usize
bzip2.encode.compress(source: []const u8, target: []u8, options: Options) error{BufferTooSmall}!usize
bzip2.encode.compressBuffered(source: []const u8, target: []u8, buffer: *encode.Buffer, options: Options) error{BufferTooSmall}!usize
bzip2.encode.Buffer   // BWT workspace (see sizes below)
```

- All levels 1-9 are implemented seats; no `error.Unimplemented` levels.
- `Options.level` maps to block size `100000 * @intFromEnum(level)`; default
  `.@"9"` matches `bzip2` and CPython `bz2.compress` (dsnet defaults to 6;
  not our reference).
- `maxCompressedLength(input_len)`: libbzip2 has no helper. A provably safe
  bound from the format: RLE1 output symbols `S <= n + n/4` (the 5/4
  expansion of 4-runs); per block entropy bits ≤ 17 × (symbols + 1 EOB) (the
  encoder caps code lengths at 17, `C:compress.c:447-451,488`); selector bits
  ≤ 6 bits per 50-symbol group; fixed per-block header ≤ 51,509 bits (105
  magic/CRC/rand/origPtr + 272 symbol map + 18 tree counts + 6 trees ×
  (5 + 258 × 33 delta) = 41 + 51,114 tree bits, 6,439 B); stream header +
  footer 112 bits. Blocks ≤ `S/99981 + 1` (a non-final block holds at least
  99981 symbols at level 1). So
  `(18 * (S + blocks) + 52_000 * blocks + 112 + 7) / 8` with `S = n + n/4`,
  `blocks = 0` when `S == 0` else `S/99981 + 1`, is provably safe — loose
  (~2.9× n at 100 KB), but covering every block. Measured worst expansion is
  ~1% on random data (+647 B on 64 KiB, +870 B on 100 KiB; empty 14 B, 1 B
  → 37 B). Recommendation: keep the provable bound in the signature; the
  sketch can tighten it with an exact derivation.
- `compress` without a buffer: carries the level-9 workspace (~7.5 MB) on the
  stack if it mirrors zstd/brotli's convenience form; that is past the 8 MiB
  `ulimit -s` practice noted in `AGENTS.md` (the zstd example lesson). Open
  decision OQ5: either keep `compress` as the stack convenience (document
  "threads need >8 MiB; use `compressBuffered`") or make the buffered form
  the only one-shot / take an allocator. `compressBuffered` is the primary
  entry point.

### 5.2 One-shot decode (brotli precedent) and buffers

```
bzip2.decode.decompress(source: []const u8, target: []u8) DecompressError!usize
bzip2.decode.decompressBuffered(source: []const u8, target: []u8, buffer: *decode.Buffer) DecompressError!usize
bzip2.decode.decompressCounted(source: []const u8, target: []u8, buffer: *decode.Buffer) DecompressError!Decompressed
bzip2.decode.Decompressed = struct { target_len: usize, source_len: usize };
bzip2.decode.Buffer       // block symbol/BWT/Huffman workspace
bzip2.decode.max_block_size: usize = 900_000;       // 100000*9 BWT symbols
bzip2.decode.max_block_expansion: usize = 46_620_000; // worst RLE1 output, level 9
```

`target` is a cap; `decompress` writes only into `target`, leaves bytes past
the returned length untouched, returns `BufferTooSmall` before any write past
it (sentinel tests). The format records no decoded size, so a caller needs
its own bound; the block expansion cap is 46,620,000 B for level 9 (`(4+255)/5
× 900,000`) and the stream total is unbounded. `decompress` ignores trailing
bytes (`Source_len` via `decompressCounted` gives the boundary); the
`Reader` handles exact boundaries.

**Proposed `decode.Buffer` layout** (~3.47 MiB; the reference's `DState + tt`
is 3,664,144 B):

| field | bytes | role |
|---|---|---|
| `tt: [900_000]u32` | 3,600,000 | inverse-BWT link/byte table (low 8 byte, high 24 next index) |
| `unzftab: [256]u32` | 1,024 | per-byte counts |
| `cftab: [257]u32` | 1,028 | cumulative counts |
| `limit: [6][258]i32` | 6,192 | Huffman decode limits |
| `base: [6][258]i32` | 6,192 | Huffman decode bases |
| `perm: [6][258]u16` | 3,096 | canonical symbol order |
| `len: [6][258]u8` | 1,548 | code lengths |
| `selectors: [18_002]u8` | 18,002 | MTF-decoded tree selectors |
| `mtf: [256]u8` | 256 | initial used bytes ascending, then live MTF list |
| `in_use: [4]u64` | 32 | symbol-map bitmap scratch |
| `min_lens: [6]u8` | 6 | per-tree min length |
| scalar state | 64 | `orig_ptr`, `nblock`, `nblock_used`, `t_pos`, CRCs, bit accumulator, counts, RLE/random state |
| **total** | **3,637,440** | + alignment padding; pin by `@sizeOf` |

- The reference's C `EState` encoder state is 55,768 B; our decode table picks
  are the exact counts above. A `Reader.Buffer` can be the same type
  (`bzip2.Reader.Buffer = bzip2.decode.Buffer`) since the streaming decoder
  reuses the block workspace; the `Reader` struct itself carries the input
  pointer and lifecycle.
- `decompress` (no buffer) puts this workspace on the stack, like brotli's
  `decompress`; document the stack requirement, and make `decompressBuffered`
  the production form. The brotli README's `Buffer` approach fits unchanged.

### 5.3 Streaming `Reader`

```
bzip2.Reader.Buffer = bzip2.decode.Buffer  // ~3.64 MB; one block workspace
bzip2.Reader.init(input: *Io.Reader, buffer: *Buffer) Reader
bzip2.Reader.reader: Io.Reader        // read through &r.reader
bzip2.Reader.err: ?Reader.Error       // cause after error.ReadFailed
bzip2.Reader.Error = error{ ...DecompressError names minus BufferTooSmall,
    StreamTooLong, ReadFailed, EndOfStream, /* optionally BadStreamStart */ };
bzip2.Reader.streamAll(input: *Io.Reader, out: *Io.Writer, buffer: *Buffer)
    error{ ReadFailed, WriteFailed }!usize
```

One `Reader` decodes one stream and consumes `input` exactly through the
byte boundary holding the footer's combined CRC + padding (leaving any next
stream unread). `streamAll` walks consecutive streams at that boundary (the
bzip2 file grammar is `BZipStream+`, and the CLI/Go/dsnet all auto-walk).
Trailing bytes after the last stream: fail closed (`BadHeader` or
`BadStreamStart` — parent chooses the name), not the CLI's warn-and-exit-0
(T4). Zero-byte input: `Truncated` for `decompress`/`Reader`; `streamAll`
treats empty input as zero streams (clean end), the gzip/brotli rule.
A block's entropy+BWT decode fills the workspace first; RLE1 expansion is
served lazily through the `Io.Reader` buffer (no 46 MB output buffer). Block
CRC is verified as the last byte of the block is produced / before the next
block's header; output delivered before that check is unverified until the
stream ends cleanly (the gzip README contract).

### 5.4 Streaming `Writer`

```
bzip2.Writer.Buffer = bzip2.encode.Buffer  // BWT workspace, level-9 max
bzip2.Writer.init(output: *Io.Writer, buffer: *Buffer, options: encode.Options) Writer
bzip2.Writer.writer: Io.Writer
bzip2.Writer.finish(w: *Writer) Io.Writer.Error!void   // required: last block + footer
bzip2.Writer.streamAll(in: *Io.Reader, out: *Io.Writer, buffer: *Buffer, options) error{ReadFailed, WriteFailed}!usize
```

The writer RLE1-accumulates into the block buffer; when `nblock >= nblockMAX`
it runs BWT/MTF/Huffman and emits the block; `finish` flushes the pending run
and final block, writes end magic + combined CRC + zero padding, and flushes
`output`. `w.writer.flush()` emits only completed output (does not cut a
partial block), so a `Writer` fed the same bytes emits the same stream as the
one-shot/CLI (byte parity). Alternative: `flush` forces a block (zstd's
semantics) — this would break byte parity on mid-stream flushes; recommend
no forced block (OQ7). `finish` after failure/finish is poisoned
`WriteFailed` (internal writer machinery). `Writer.Buffer` size:

- Reference shape at level 9: **7,518,052 bytes** (7.17 MiB; formula
  `8*100000*level + 318,052`; level 1 = 1,118,052). Our implementation can
  use the same workspace size (safest for the port) or a separate-buffer
  layout of ~6.6 MB; recommend exporting `encode.Buffer` fixed at the level-9
  envelope (7,518,052 B) and `Writer.Buffer = encode.Buffer`, with
  `Options.level` runtime 1..9. An optional comptime `Buffer(level)` could
  shrink low levels (the zstd/brotli pattern); that is OQ5.
- One-shot `compress` with runtime level also needs level-9 workspace; see
  OQ5 for the stack/buffer policy.

### 5.5 Error set proposal

Named one per corruption class (finer than libbzip2's three codes, mapped to
the reference and Go messages so the conformance table can pin each):

| our name | reference site / Go message | condition |
|---|---|---|
| `BufferTooSmall` | one-shot only | `target` cannot hold decoded output |
| `Truncated` | `BZ_UNEXPECTED_EOF`; Go `unexpected EOF` | input ends inside header/block/trees/symbols/footer |
| `BadHeader` | `BZ_DATA_ERROR_MAGIC`; Go `bad magic value`/`non-Huffman entropy encoding`/`invalid compression level` | `BZh[1-9]` violated |
| `BadBlockMagic` | `BZ_DATA_ERROR` (CLI prints CRC error); Go `bad magic value found` | 48-bit block/end marker unknown |
| `WrongBlockChecksum` | `BZ_DATA_ERROR`; Go `block checksum mismatch` | BlockCRC mismatch |
| `WrongStreamChecksum` | `BZ_DATA_ERROR`; Go `file checksum mismatch` | combined CRC mismatch |
| `BadSymbolMap` | `BZ_DATA_ERROR`; Go `no symbols in input` | `nInUse == 0` |
| `BadTreeCount` | Go `invalid number of Huffman trees` | `nGroups ∉ 2..6` |
| `BadSelectorCount` | Go `no tree selectors given` | `nSelectors == 0` |
| `BadSelector` | `BZ_DATA_ERROR`; Go `tree index too large` / `insufficient selector indices...` | selector value ≥ nGroups or list exhausted |
| `BadCodeLength` | Go `Huffman length out of range` | length outside 1..20 (initial or delta) |
| `BadHuffmanCode` | `BZ_DATA_ERROR`; Go `empty Huffman tree`/`equal symbols...` | code >20 bits or pattern outside table (and degenerate policy, T3) |
| `BadRunLength` | `BZ_DATA_ERROR`; Go `repeat count too large` / `repeats past end of block` | RLE2 `N >= 2 MiB`, or run overruns block size |
| `BlockOverflow` | `BZ_DATA_ERROR`; Go `data exceeds block size` | symbol count reaches `nblockMAX` |
| `BadOrigPtr` | `BZ_DATA_ERROR`; Go `origPtr out of bounds` | origPtr outside `nblock` |
| `BadBwt` | `BZ_DATA_ERROR` | cftab/unzftab checks or BWT pointer out of bounds |
| `BadRle` | `BZ_DATA_ERROR`; dsnet `missing terminating run-length repeater` | RLE1 missing count byte / overrun |
| `RandomizedUnsupported` | (only if policy rejects flag 1; T2) | omitted if we accept randomized blocks |

`Reader.Error` is the `DecompressError` names minus `BufferTooSmall`, plus
`StreamTooLong`, `ReadFailed`, `EndOfStream`, and (optionally)
`BadStreamStart` for trailing bytes at a stream-start position (the brotli
split; otherwise reuse `BadHeader`).

### 5.6 Limits and amplification

- Stream level 1..9 → block symbol capacity 100,000..900,000; encoder flush
  threshold `100000*L - 19`.
- Decoded per-block cap: 46,620,000 bytes at level 9 (RLE1 4+255 per 5
  symbols); a single stream can have unlimited blocks, so a one-shot target
  is a caller cap; a Reader must not allocate the expansion.
- Huffman decode lengths 1..20; nGroups 2..6; alphaSize ≤258; nSelectors
  wire 15 bits, stored ≤18002; Huffman encode max 17 bits.
- RLE2 run guard `N < 2*1024*1024`; origPtr `< nblock` and early ≤10+100000L.
- No allocation on any codec path; all buffers caller-owned; `mov`/`copy`
  through fastmem only.

## 6. Oracle plan

`just bzip2-oracle` — conformance lane in both directions, over the existing
oracle plumbing (`scripts/oracle_common.py`; harness `src/bzip2/oracle.zig`,
built by `zig build bzip2-oracle-harness`; `build.zig` `oracle_codecs` gains
`bzip2`, `example_codecs`/`bench_codecs` later per parent). Script
`scripts/bzip2_oracle.py`, Go helper `scripts/bzip2_go/` (a tiny module
importing only stdlib `compress/bzip2`, similar to `scripts/brotli_go`).

References and rows:

1. **Python `bz2`** (stdlib, links libbz2 1.0.8; verified):
   - Encode: `bz2.compress(data, level)` for levels 1-9; assert our one-shot
     (and fed-once `Writer`) bytes equal `bz2.compress` and `bzip2 -<l> -c`
     on the corpus + boundary shapes.
   - Decode: `bz2.decompress(stream)` for every reference-produced stream;
     `BZ2Decompressor` for exact-boundary/unused_data rows.
   - Note CPython quirks in the script: `bz2.decompress(b"") == b""`;
     `bz2.decompress` ignores non-stream trailing garbage (see table §0.3);
     `BZ2File`/`BZ2Decompressor` differ. Do not use `bz2.decompress` as the
     verdict oracle for trailing bytes — assert our behavior explicitly.
2. **`bzip2` CLI 1.0.8** (nixpkgs):
   - Encode: `bzip2 -<1..9> -c` on stdin (and file form) vs our bytes.
   - Decode: `bzip2 -d -c` and `bzip2 -t` on good and corrupt streams; record
     exit codes and stderr (data integrity vs is-not-bzip2 vs unexpected EOF).
   - Version gate: `bzip2 --version` starts `bzip2, a block-sorting file
     compressor. Version 1.0.8` (admit 1.0.8; the flake pins nixpkgs 1.0.8).
   - Trailing/concat rows: `s+s` decode; `s+XYZ`/`s+\0` -> CLI warns exit 0
     vs our fail; `s+B` -> CLI exit 2; empty input; empty stream.
   - Corrupt battery: bit flips in BlockCRC, data, block magic, end magic,
     combined CRC; truncations at every structural boundary; bad header
     (`BZx`, `BZh0`, `BZ01`).
   - Randomized row: either our decoder matches libbzip2 on the verified
     randomized stream (if T2 accepts) or our refusal is pinned; Go/dsnet
     reject either way.
3. **Go `compress/bzip2`** via `scripts/bzip2_go` (Go 1.27.4, decode only):
   decode every good stream and assert byte equality; assert every corrupt
   stream's verdict matches or is documented (compare failure/success and
   the Go error string against §5.5's mapping). Go is also a benchmark arm;
   it cannot encode.
4. **Flake / recipes** (parent-owned shared files; report only):
   - `flake.nix`: add `bzip2` to the packages list (nixpkgs `bzip2` 1.0.8
     verified; provides `bzip2`, `bunzip2`, `bzcat`, `bzip2recover`; the
     Python oracle rides CPython's own libbz2 1.0.8, no extra dep).
   - `justfile`:
     ```
     [doc("Check bzip2 against python3's bz2 (libbz2 1.0.8), the bzip2 CLI, and Go's compress/bzip2 in both directions, levels 1-9")]
     [group("conformance")]
     bzip2-oracle:
         zig build bzip2-oracle-harness
         go build -C scripts/bzip2_go -o ../../zig-out/bin/bzip2-go .
         uv run scripts/bzip2_oracle.py
     ```
   - Corpus shapes: empty, 1 byte, small text, repeated/periodic (`"ab"*k`
     for origPtr tie order), RLE runs (3/4/5/255/256/259 boundaries),
     random incompressible, multi-block sizes around `100000*L - 19` for
     L=1,2,9, and a >1 MB text/binary mix. Every shape at levels 1-9 where
     the row is an encode parity row; decode rows cover all levels too.
   - With our decode landed first, the oracle can run decode rows before the
     encoder slices; encode rows join when `encode`/`Writer` land (the
     `brotli` lane precedent: decode first, encode pinned later).
   - Optional dsnet reader/writer rows: `go build -C scripts/bzip2_go` can
     also link dsnet/compress (BSD-3) as a secondary decode oracle; its
     writer is not a byte-parity target (different BWT/Huffman heuristics).

## 7. Fixture inventory

### 7.1 Go stdlib `compress/bzip2` (BSD-3-Clause, Go Authors)

- `testdata/` (9 files, 228 KB): `e.txt.bz2` (43,149 B, digits of e;
  benchmark), `Isaac.Newton-Opticks.txt.bz2` (132,469 B, text),
  `random.data.bz2` (16,846 B), `pass-random1.bz2` (1,309 B) +
  `pass-random1.bin` (1,024 B), `pass-random2.bz2` (125 B) +
  `pass-random2.bin` (65 B, full symbol range), `pass-sawtooth.bz2` (2,017 B,
  1 MiB sawtooth), `fail-issue5747.bz2.base64` (9,771 B text — RLE2 buffer
  overrun regression, must fail). All are `BZh9`-level streams.
- `bzip2_test.go` `TestReader` (12 inline vectors, hex or files):
  "hello world\n" (hex), **concatenated files** (two copies), 32 B zeros,
  1 MiB zeros (decompress-without-huge-buffer), random1, random2 (full symbol
  range), random with RLE1 stage (hex in/out), 1 MiB sawtooth, issue 5747
  fail (RLE2 overrun), out-of-range selector issue 8363 fail, bad block size
  issue 13941 fail, bad Huffman delta fail. Plus `TestBitReader` (8 bit
  values + EOF), `TestMTF` (5 vectors), `TestZeroRead`.
- `bzip2_test.go` benchmark inputs: `e.txt.bz2`, `Newton`,
  `random.data.bz2`; no encoder fixtures.
- License: BSD-3-Clause; port inline vectors to `src/bzip2/golden.zig` and
  the testdata files as `.base64` with THIRD_PARTY attribution when the
  conformance lane lands them (the `src/gzip`/`src/flate` precedent).

### 7.2 libbzip2 1.0.8 samples (bzip2-1.0.6-style permissive license)

- `sample1.bz2` (32,348 B, `BZh1`) / `sample1.ref` (98,696 B);
  `sample2.bz2` (73,732 B, `BZh2`) / `sample2.ref` (212,340 B);
  `sample3.bz2` (235 B, `BZh3`) / `sample3.ref` (120,244 B). All three decode
  to `.ref` here (verified), and `bzip2 -1/-2/-3 -c < sample*.ref` reproduces
  the exact `sample*.bz2` bytes here (verified; the upstream self-test is
  `C:Makefile:56-70`).
- License: bzip2 `LICENSE` (SPDX `bzip2-1.0.6`, permissive; retain copyright/
  notice, do not misrepresent origin; attribution row if vendored). Source
  tarball sha256 in §0.

### 7.3 dsnet/compress `bzip2` (BSD-3-Clause)

- `bzip2/reader_test.go` — **69 named vectors** in its hex/bit-string DSL:
  `EmptyString`, `EmptyOutput`, `EmptyOutput9S` (nine concatenated empty
  streams, consumes 126 B), `InvalidStreamMagic/Version`, `DeprecatedVersion`
  ('0'), `InvalidLevel`, `InvalidBlockMagic`, `DeprecatedRandomization`,
  `Truncated1..10`, `HelloWorld*`, `Banana0..6`, `MinTrees/MaxTrees`,
  `SuboptimalTrees`, `MinTreeSels/MaxTreeSels`, `InvalidTreeSels1/2`,
  **`JunkPadding`** (nonzero padding accepted), `MinSymMap`,
  `SuboptimalSymMap1/2`, `InvalidSymMap`, `EmptyBlock`, `InvalidBlockChecksum`,
  `InvalidStreamChecksum`, `RLE1-1..5`, `RLE2-1..6`, `PrefixBits1..7`,
  `MaxPrefixSymbols`, `PrefixTrees1..3`, **`NonReversibleBWT`** (a
  non-bijective BWT accepted, output 404×'a'), `Fuzz1`/`Fuzz2` (trailing
  single/2-byte continuation). This is the best available corrupt-stream
  corpus and error-taxonomy cross-check.
- `bzip2/rle1_test.go` — 20 decoder vectors (including `aaaa` without count
  fails, `aaaa\xff` = 259 copies, `aaaa\xfb` = 255, split runs).
- `bzip2/prefix_test.go` — degenerate Huffman tree vectors; `mtf_rle2_test.go`
  RLE2/MTF vectors; `bwt_test.go` + `testdata/*.bin/.bwt` five BWT
  input/output pairs (gauntlet_test3, silesia_ooffice, silesia_xray,
  testfiles_test3, testfiles_test4; ~1-1.6 KB each).
- `testdata/` round-trip shapes (`binary.bin` 312 KB, `digits.txt` 97 KB,
  `huffman.txt` 256 KB, `random.bin` 256 KB, `repeats.bin` 256 KB,
  `twain.txt` 378 KB, `zeros.bin` 256 KB) — corpus candidates, not golden
  compressed streams.
- License: BSD-3-Clause (`LICENSE.md`); attribute Joe Tsai and The Go Authors
  if vectors are ported.

### 7.4 Randomized-block vectors and corrupt streams

- Real randomized streams were produced by running bzip2-0.1
  `--repetitive-fast` on repetitive inputs (GPLv2 binary, run as a tool only;
  output data was decoded byte-exact by libbz2 1.0.8/Python and rejected by
  Go). If the decoder accepts randomization (T2 recommendation), generate a
  small randomized fixture with our own test-side encoder or hand-build one
  in `golden.zig` rather than committing a GPL-tool output; the schedule is
  fully specified by the macros in `C:bzlib_private.h:129-149` and verified
  against the 0.1 output.
- Corrupt fixtures: Go `fail-issue5747.bz2.base64` (already `.base64` text),
  Go inline issue 8363/13941/bad-delta vectors, dsnet's 69 cases above, and
  the bit-flip/truncation battery generated by the oracle lane.
- No fixture files are committed by this research lane (only this notes file).

## 8. Competitor inventory

The fleet boxes (and the nix devshell) carry:

- **libbz2 1.0.8 (C, bzip2-1.0.6-style permissive license) — the reference and
  the native ceiling.** Shipped as the CLI (`bzip2`, `bunzip2`, `bzcat`,
  `bzip2recover`) and library `libbz2.so.1` in nixpkgs `bzip2` 1.0.8;
  CPython's `_bz2` links the same library. Both directions (encode levels
  1-9, decode), streaming C API, deterministic bytes. Numbers mean: the
  native arm and the byte-parity oracle; its 7.5 MB/3.66 MB level-9 memory
  and BWT-sort cost are the baseline. Also the source of the incompressible
  overhead profile (~1% expansion).
- **Go stdlib `compress/bzip2` (Go 1.27.4, BSD-3-Clause) — decode-only Go
  arm.** Streaming `io.Reader`, heap-allocates `tt` (`blockSize*4` bytes per
  block) and Huffman node slices, rejects randomized blocks, auto-walks
  concatenated streams, fails closed on trailing bytes. Numbers mean: the Go
  decode class the fleet row races (the plan's klauspost seat); it cannot
  encode, so the encode fleet grid has no Go stdlib row.
- **klauspost/compress (v1.18.0-5-g8df4d01 local checkout, BSD-3-Clause) —
  absent for bzip2.** A full find for `*bzip*` and a grep for `bzip2` over
  `*.go` return 0 files; its README lists no bzip2 package. Recorded as a
  competitor-set gap (the brotli M6 precedent: klauspost had no brotli either).
- **Zig 0.17.1 std — absent.** 0 bzip2 files; no in-tree arm or fixtures.
- **dsnet/compress master (BSD-3-Clause) — pure-Go decoder and writer.**
  Decoder is a reference-quality port (SA-IS BWT, C-equivalent degenerate
  Huffman handling, multi-stream); writer uses SA-IS BWT and its own Huffman
  tree heuristic (`D:writer.go:221-330`), so it is a valid-stream arm, **not**
  a byte-parity target. Optional fleet/Go arm if a second Go implementation
  is wanted; builds from the pinned module (go.mod deps fetched).
- **Python `bz2` (PSF) — oracle only**: thin binding over libbz2 1.0.8; no
  separate performance number (identical core to libbz2). Useful as the
  encode oracle because `bz2.compress(data, level)` is byte-identical to the
  CLI (verified 90/90).

## 9. Slice plan (decoder first, then encoder)

Each slice is a contract for the implementation lane; paths under
`src/bzip2/` (plus the shared files the parent owns: `src/root.zig`,
`build.zig`, `justfile`, `flake.nix`, `CHANGELOG.md`, `examples/`, `bench/`,
`docs/`).

**Decoder (first):**

1. **D1 — `crc32.zig`, `bits.zig`, `common.zig`** (or constants in root):
   CRC-32/BZIP2 kernel (`0x04C11DB7`, MSB-first, init/xorout `0xFFFFFFFF`,
   check `0xFC891918`; block CRC vs combined-fold helpers); MSB-first bit
   reader (aligned 8/16/24/32/48-bit reads, `readBits`, byte-align/padding
   discard, `Truncated` on EOF; Go `TestBitReader` vector); bit writer later
   shared with encoder; constants (`BZh`, magics, `BZ_MAX_ALPHA_SIZE=258`,
   `BZ_MAX_SELECTORS=18002`, `BZ_N_GROUPS=6`, `BZ_G_SIZE=50`, `BZ_MAX_CODE_LEN`,
   `rNums[512]` if T2 accepts randomization). Tests: CRC check value and the
   `"hello world"` stored bytes `.base64` fixture; bit-order tests.
2. **D2 — `frame.zig`, `huffman.zig`**: stream header (`BZh`+level), 48-bit
   block/end magic dispatch, block header fields (BlockCRC, randomized,
   origPtr), symbol map, nGroups/nSelectors/selectors MTF, Huffman delta
   lengths, `limit`/`base`/`perm` table construction and symbol decode,
   footer + combined CRC + padding, the error names (`BadHeader`,
   `BadBlockMagic`, `BadSymbolMap`, `BadTreeCount`, `BadSelectorCount`,
   `BadSelector`, `BadCodeLength`, `BadHuffmanCode`, `Truncated`). Tests:
   header/level rejects, symbol map examples (Go/dsnet vectors), selector
   tests, degenerate-tree policy fixtures (`D:reader_test.go` PrefixTrees).
3. **D3 — `block.zig`, `bwt.zig`**: MTF/RLE2 symbol stream over selectors in
   50-symbol groups into `tt` (block-size cap, run guard, EOB); inverse BWT
   (`unzftab`/`cftab`/`tt` link build and walk, bounds); RLE1 expansion state
   machine (missing count byte, 4..259 counts, lazy emission); block CRC check
   + combined CRC fold; randomized mask branch if accepted. Tests: Go
   `TestReader` inline vectors (hello, concat, zeros, random, RLE1, sawtooth,
   failures), libbzip2 samples, dsnet RLE1/RLE2/BWT vectors, corrupt CRC and
   truncations.
4. **D4 — `decode.zig`**: one-shot `decompress`, `decompressBuffered`,
   `decompressCounted`, `decode.Buffer`, `DecompressError`, `max_block_size`,
   `max_block_expansion`; target cap, sentinel overrun checks, exact source
   boundary in `Decompressed`; tests pin `@sizeOf(decode.Buffer)` and README
   figures.
5. **D5 — `Reader.zig`**: `Io.Reader` over one stream, exact boundary,
   block workspace in caller `Buffer`, lazy RLE1 serving, sticky lifecycle/
   `err`/`StreamTooLong`/`EndOfStream` per `src/internal/AGENTS.md`, and
   `streamAll` multi-stream walk; trailing/empty policy per T4/T5. Also
   `golden.zig` accumulation (inline vectors + `.base64` fixtures) and the
   decoder fuzz targets (fuzz-engineer lane).
6. **O1 — oracle lane** (can start after D2/D3): `oracle.zig` harness +
   `scripts/bzip2_oracle.py` + `scripts/bzip2_go/` + `just bzip2-oracle`
   (parent adds build.zig oracle_codecs, justfile recipe, flake bzip2).

**Encoder (after decoder):**

7. **E1 — `encode_bwt.zig`, `encode_huffman.zig`**: RLE1 encode + block
   buffer flush state machine (`nblockMAX = 100000*L - 19`, pending-run
   semantics); BWT sort with libbzip2 tie order (descending start position)
   and `origPtr`; MTF/RLE2 encode; `sendMTFValues` (4 iterations, group
   thresholds, selector MTF), `hbMakeCodeLengths` (max 17), `hbAssignCodes`,
   tree/symbol serialization; bit writer. Tests: unit rows for RLE1/RLE2/
   code-lengths, and intermediate byte parity against libbz2 on small blocks.
8. **E2 — `encode.zig`**: one-shot `compress`/`compressBuffered`,
   `Options`, `Level`, `encode.Buffer`, `maxCompressedLength`, empty input,
   error `BufferTooSmall`; byte-parity tests vs CLI/Python levels 1-9.
9. **E3 — `Writer.zig`**: streaming `Io.Writer` + `Writer.Buffer` + `finish`
   + `streamAll`; byte-parity (fed-once equals one-shot/CLI), `flush` policy,
   poisoned finish; `examples/bzip2.zig` + bench rows later (parent).

Fuzz targets (fuzz-engineer lane): decoder structural/truncation/corruption
targets (BWT/RLE1/run bounds, degenerate trees, selector exhaustion, RLE2
overflow, amplification), randomized-flag target if accepted, encoder
round-trip/differential (vs libbz2 CLI via oracle), and sentinel overrun
checks on every decode.

## 10. Open decisions for the parent (with recommendations)

- **OQ1 — no vendored spec (accept reference-source citations).**
  Recommendation: accept `docs/specs/` unchanged; every requirement cites
  `C:<file>:<line>` and `T §` from this note. Do not commit a binary PDF/docx;
  do not text-extract-and-edit a "verbatim" spec.
- **OQ2 — randomized blocks: accept or reject?** libbzip2 decodes flag=1 with
  the `BZ2_rNums[512]` mask (verified on real 0.1-generated streams), while Go
  and dsnet reject it as deprecated. Recommendation: **accept** (implement
  the mask, ~512-entry table + one XOR on the RLE1 output path, per-block
  state); encoder always writes 0. Cost is small and it keeps libbzip2 as the
  complete conformance oracle. If the parent prefers the Go/dsnet posture,
  add `RandomizedUnsupported` and pin it in the oracle.
- **OQ3 — degenerate/incomplete Huffman trees.** The C decodes via
  `limit`/`base`/`perm` without completeness validation and only errors on
  out-of-range patterns; dsnet replicates this, Go tolerates superfluous
  levels, Tsai calls the trees "technically invalid". Recommendation: port
  the reference decode-table construction exactly (matching what libbzip2
  accepts), but make the `perm` index bound `alphaSize`-safe (reject cleanly
  where C would read uninitialized memory); pin with dsnet `PrefixTrees*`
  and a crafted incomplete tree; record any divergence where C accepts and
  we reject as a T-row.
- **OQ4 — stream boundary, concatenation, trailing bytes, empty input.**
  Recommendation: one stream per `Reader` at the exact byte boundary;
  `streamAll` walks consecutive streams (file grammar `BZipStream+`; CLI, Go,
  dsnet, Python all decode concatenation); trailing non-stream bytes fail
  closed (`BadHeader`/`BadStreamStart`); `decompress` ignores trailing (or
  returns `source_len` via `decompressCounted`); zero-byte input `Truncated`
  for single-stream entries, `streamAll` returns zero streams; valid empty
  stream is the 14-byte `BZh<L>` + footer + 0. This is the brotli/gzip shape,
  not the CLI's warn-and-exit-0.
- **OQ5 — Buffer sizes and the one-shot stack policy.** `decode.Buffer` =
  3,637,440 B proposed (reference 3,664,144 B); `encode.Buffer` = 7,518,052 B
  at level 9 (level-1 workspace 1,118,052 B). Recommendation: mirror brotli
  for decode (`decompress`, `decompressBuffered`, `decompressCounted`), with
  the unbuffered form documented as heavy-stack; for encode make
  `compressBuffered` primary and decide whether `compress` keeps a ~7.5 MB
  stack local (risky under 8 MiB `ulimit -s`) or requires the buffer / takes
  an allocator. Decide fixed level-9 `encode.Buffer` (simple, recommended)
  vs a comptime `Buffer(level)` that scales with level.
- **OQ6 — encoder parity scope and default.** Recommendation: byte-pin all
  levels 1-9 (one algorithm, block-size parameter) to libbzip2 1.0.8 CLI /
  Python `bz2.compress`; default `Options.level = 9` (CLI/Python default);
  port the BWT descending-position tie order (T9) and `hbMakeCodeLengths`
  exactly; `Writer` does not force blocks on flush so fed-once equals
  one-shot. If a tie corner proves unportable, pin it as a documented
  divergence, not a class fallback.
- **OQ7 — `Writer.writer.flush()` semantics.** Recommendation: flush only
  emits already-completed output; it never cuts a partial block (preserves
  byte parity and the format's data-determined block boundaries); `finish`
  is required and writes the last block + footer + padding. If zstd-style
  forced block flushes are wanted later, they are a separate option.
- **OQ8 — error vocabulary.** Recommendation: the §5.5 names, one per
  corruption class, with `BadBlockMagic` distinct from CRC errors (the CLI
  conflates both into "Data integrity error"; our conformance oracle asserts
  exact names and the Go messages map through). Decide whether the Reader
  uses `BadStreamStart` for a bad continuation header or reuses `BadHeader`.
- **OQ9 — `maxCompressedLength`.** libbzip2 has no helper; recommendation:
  export a provably safe bound (RLE1 5/4 × 17-bit Huffman + per-block header
  overhead) in `encode.maxCompressedLength(input_len)` (level-independent,
  using the level-1 block count worst case), and let the sketch tighten it
  only if a test proves it; do not use an empirical 1% margin as a guarantee.
- **OQ10 — `Options.Level` type.** The current repo has `enum(u8)` levels in
  flate/zstd/gzip; bzip2's 1-9 are all implemented and contiguous. Use
  `enum(u8) { @"1"..@"9" }` with `fromInt` or a plain `u8` 1..9 validated at
  the boundary — parent picks to match the current level-API convention.

## 11. Ranked ambiguities (the ones most likely to bite before the sketch)

1. **Degenerate Huffman tables (OQ3).** The only place the reference
   *accepts* structurally invalid codes (and the C reads an uninitialized
   `perm` slot for out-of-alphabet patterns). A strict decoder rejects
   streams from real buggy encoders; a literal port is unsafe. Decide the
   exact accept/reject boundary and pin it before D2 lands.
2. **Randomized blocks (OQ2).** libbzip2 vs Go/dsnet disagree; the bit is
   in every block header and a decoder that rejects it cannot decode old
   files (0.1 streams verified). Small cost to accept; decide before D3.
3. **Boundary/trailing/empty policy (OQ4).** Four references give four
   behaviors; the CLI exits 0 with a warning on trailing garbage, Go/dsnet
   fail, CPython silently ignores non-stream tails and errors on header
   prefixes, and `bz2.decompress(b"")` returns empty while real decoders
   fail. Pin the reader/walk contracts before D4/D5 and oracle rows.
4. **Buffer stack policy (OQ5).** 3.64 MB decode and 7.5 MB encode workspaces
   are not KiB stack scratch; brotli's `decompress` carries 2.6 MB on the
   stack while the zstd example's 8.4 MB stack buffer segfaulted under an
   8 MiB stack limit. Decide `compress` vs `compressBuffered` and fixed vs
   per-level Buffer before the README.
5. **Encoder BWT tie order and Huffman heuristics (OQ6).** Byte parity is
   feasible and deterministic, but equal rotations must sort by descending
   start position (verified) and `hbMakeCodeLengths`/`sendMTFValues` ties
   must be ported exactly; a naive BWT/stable-sort or reordered heap yields
   valid but non-identical streams on periodic inputs.
6. **RLE1 / block-flush edge cases and amplification (D18/E2).** The
   encoder reserves 19 bytes (`nblockMAX = 100000*L - 19`), caps runs at 255
   (count ≤251), while the decoder accepts count 255 (259 bytes) and a block
   can expand to 46.62 MB. The block flush and pending-run state at the
   boundary decide multi-block byte parity; the amplification is the fuzz
   lane's first target.
7. **Magic error classification and padding (T6/T7).** libbzip2 treats bad
   block/end magic as `BZ_DATA_ERROR` (CLI prints "Data integrity error"),
   while our finer `BadBlockMagic` is a deviation in error text only; and
   nonzero padding must be accepted (all references do) even though the
   encoder emits zeros.
8. **Empty stream vs empty input and `nSelectors` overrun (T5/T10).** The
   empty stream is a valid 14-byte object; zero input is not. `nSelectors`
   above 18002 must be read and clamped, not rejected; a decoder that
   rejects it diverges from libbzip2.

## 12. Divergence register (T-rows)

- **T1 — no official spec.** libbzip2 1.0.8 source is the contract; Tsai is
  descriptive (based on 1.0.6, silent on randomization, warns on degenerate
  trees). No vendored spec. Decision: cite both; never claim a norm beyond
  what the source does.
- **T2 — randomized flag.** libbzip2 accepts and decodes (mask
  `BZ2_rNums[512]`, per-block state); Go (`Go:bzip2.go:241-244`) and dsnet
  (`D:reader.go:168-170`) reject. Verified: real 0.1 streams decode byte-exact
  in CLI/Python, rejected by Go. Recommendation: accept (see OQ2).
- **T3 — incomplete/degenerate Huffman trees.** C builds `limit`/`base`/`perm`
  without a Kraft check and errors only on out-of-range patterns
  (`C:decompress.c:91-100`; `C:huffman.c:170-200`); Go tolerates superfluous
  levels (`Go:huffman.go:175-207`); dsnet ports the C exactly (`D:prefix.go`,
  `D:reader_test.go` PrefixTrees). Recommendation: C behavior with a safe
  `alphaSize` bound (OQ3).
- **T4 — trailing/concatenation.** See table §0.3: CLI warns exit 0 on
  non-header trailing garbage, exit 2 on a header prefix; Go/dsnet fail;
  CPython loops streams, ignores non-stream leftover, errors on header
  prefix. Recommendation: single-stream Reader + `streamAll` walk, fail
  closed on trailing garbage (OQ4).
- **T5 — empty.** Empty stream = 14 bytes valid; zero-byte input fails in
  CLI/BZ2File/Go/dsnet but `bz2.decompress(b"")` returns `b""` (CPython
  loop quirk). Recommendation: zero input `Truncated`, empty stream
  decoded, `streamAll` clean on zero bytes (OQ4).
- **T6 — padding.** Nonzero padding accepted by libbzip2 (ignored after the
  32-bit CRC), Go (discarded, `Go:bzip2.go:201-206`), dsnet (`JunkPadding`);
  `T §2.2.4` says need not be zero. Recommendation: ignore on decode, emit
  zeros.
- **T7 — malformed block/end magic classification.** libbzip2 returns
  `BZ_DATA_ERROR` (not MAGIC) after the header; CLI reports it as a CRC/data
  integrity error; Go reports `bad magic value found`; only bad stream header
  is `BZ_DATA_ERROR_MAGIC`. Recommendation: distinct `BadHeader` vs
  `BadBlockMagic` names (OQ8).
- **T8 — RLE1 count range.** Encoder caps run at 255 and emits count ≤251
  (`C:bzlib.c:260-284`); decoder accepts count 0..255 (4..259 copies,
  `T §2.2.1.1`; dsnet tests `aaaa\xff`). A block ending after 4 equal bytes
  with no count byte is invalid (`D:rle1_test.go:102-106`). Amplification cap
  46,620,000 B/block at level 9.
- **T9 — BWT equal-rotation tie order.** libbzip2's fallbackSort and mainSort
  order identical rotations by descending start position (`origPtr = count-1`
  for `"ab"*k`, `"abc"*k`; verified small and large, both sort paths). A
  different BWT sort must reproduce this tie order for byte parity; otherwise
  decoded output is identical but compressed bytes differ.
- **T10 — nSelectors past BZ_MAX_SELECTORS.** libbzip2 reads all unary
  selectors, stores/uses first 18002 and clamps (`C:decompress.c:291-306`);
  Go reads up to 32767. Recommendation: match libbzip2 (accept/clamp, never
  reject for count alone).
- **T11 — non-reversible BWT accepted.** A hand-built BWT whose link chain
  repeats can decode without error in C (dsnet `NonReversibleBWT` expects
  404×'a'); bound the walk by `nblock` (and `tPos < nblock`) but do not add
  a bijectivity check the reference lacks. C's `BZ_GET_FAST` bound is the
  looser `100000*blockSize100k`; our stricter `nblock` bound is a safety
  improvement that no valid stream hits.
