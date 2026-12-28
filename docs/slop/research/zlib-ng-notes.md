# zlib-ng survey

Read: zlib-ng 2.4.0 (develop `b948358`, 2026-12-27), `README.md`, `deflate.c`,
`deflate_quick.c`, `deflate_slow.c`, `deflate_rle.c`, `inffast.c`,
`inflate.c`, `inftrees.c`, `arch/` tree, `chunkset_tpl.h`, `compare256_c.c`,
`arch/arm/crc32_armv8.c`, `arch/shared/crc32_hw_common_tpl.h`,
`arch/x86/crc32_pclmulqdq_tpl.h`, `arch/arm/adler32_neon.c`,
`arch/x86/adler32_avx2.c`. License: zlib (permissive). Our flate encoder and
decoder are already shaped after the same references (flate-notes §5.3); this
note is what the rest of zlib-ng offers now.

## What exists there, and whether it applies here

| zlib-ng piece | What it is | Fit here |
| --- | --- | --- |
| `arch/arm/crc32_armv8.c`, `arch/shared/crc32_hw_copy_impl_tpl.h` | ARMv8 `crc32x/b/h/w` instructions for the ISO 3309 CRC-32 | **Taken**: `src/internal/crc32.zig` now uses `crc32x` on aarch64 targets with the `crc` feature, slice-by-16 elsewhere. gzip decode 2-4x faster locally (`gzip-crc-hw-20261228.md`). |
| `arch/x86/crc32_pclmulqdq_tpl.h` (and VPCLMUL/Chorba) | PCLMULQDQ folding for the same CRC-32 | **Open**: x86's SSE4.2 `crc32` instruction is Castagnoli, not this polynomial. zlib-ng's PCLMUL kernel is ~500 lines with SSSE3 tail handling and Barrett reduction; a 128-bit-only port is feasible, and qemu-x86_64 can verify it. Not done now. |
| `arch/*/adler32_*` (SSSE3, SSE4.2, AVX2, AVX512/VNNI, NEON, dotprod, VSX, ...) | Wide Adler-32 kernels | **Open, smaller**: `src/zlib/adler32.zig` is a 16-byte `@Vector` kernel; fleet zlib decode is 1.78-1.92x behind zlib-ng on the Intel targets and 0.52-0.60 ahead on the Graviton targets (`m3-fleet-20261010.md`). A 32-byte/AVX2-shaped accumulation (dot-product or wider lanes) is the candidate; no local x86 measurement path. |
| `arch/*/compare256_*`, `compare256_c.c` | 256-byte SIMD longest-match compare | **Open**: `Window.matchLength` in `src/flate/encode.zig` compares eight bytes per iteration with `@ctz`; levels 6/7/9 share it. A 32-byte compare could shorten long-match scans on rle/text. Level 6 output is byte-pinned to klauspost, so only the compare algorithm may change, and any change must keep the bytes. Not measured yet. |
| `arch/*/chunkset_*`, `chunkset_tpl.h` | SSE2/SSSE3/AVX2/NEON match copies for inflate | **Not needed**: our inflate fast path copies 16 or 8 bytes past the match into free window and beats zlib-ng on all seven fleet targets (flate decode zc/zlib-ng 0.52-0.85, `m3-fleet-20261010.md`). An earlier pattern-copy attempt measured slower on RGBA (`flate-packed-entries-20261102.md`). |
| `arch/*/slide_hash_*` | SIMD window hash-table rebasing | **Not applicable**: our finder tables hold absolute wrapping positions and never slide; the `Writer` rebases only its buffer (`src/flate/AGENTS.md`, "Writer layout"). |
| `deflate_quick.c` | Level 1: fixed-Huffman, head-only hash, no skip heuristic | **No gain**: our level 1 is already 3-4x faster on the fleet (flate compress zc/zlib-ng 0.25-0.35) and fixed-only as zlib-ng's is. |
| `deflate_fast/slow/medium.c`, `deflate_medium_tpl.h` | zlib/zlib-ng hash-chain and lazy classes | **No**: different byte output and different level curves. Our level 6 is byte-pinned to klauspost/compress; levels 7/9 are original (`src/flate/AGENTS.md`). Their speed advantage on literal-heavy shapes (level 6 2.3-3.1x behind zlib-ng on text/html/rle, `encoder-seats-fleet-20261017.md`) comes from the whole emitter/parser design and cannot be copied without breaking the pin. |
| `deflate_rle.c`, `deflate_huff.c`, `deflate_stored.c` | `Z_RLE`, `Z_HUFFMAN_ONLY`, `Z_FIXED` strategies | **Feature gap, not a port**: our `flate.encode.Strategy` is `{ default, filtered }` and `Level` is `{1,6,7,9}`. PR #2599 (four-byte run check in `deflate_rle.c`) was assessed and rejected for that reason. If an RLE strategy is ever added, its check is a small port. |
| `inflate.c`, `inffast.c`, `inftrees.c` | The inflate loop and table builder | **No**: our decoder is faster than zlib-ng's on every fleet target; the packed 32-bit table entries and fast-symbol loop already did this job (`flate-fast-inflate-20261101.md`, `flate-packed-entries-20261102.md`). |
| `crc32_copy_*` (COPY mode inside the CRC kernels) | Fused copy+CRC during inflate | **Open**: our gzip hook folds the checksum on window fill, separate from the copy to the caller. Fusing would touch the container driver; the kernel change alone gave the measured gain. |
| `crc32_chorba*`, `crc32_braid*` | Table-driven software CRC alternatives | **Low value here**: aarch64 now uses instructions; the x86 gap needs PCLMUL, not a different table loop. Could help non-hardware targets (s390x) but no measured need. |
| `gzlib.c`, `gzread.c`, `gzwrite.c`, `compress.c`, `uncompr.c` | gzFile I/O and convenience wrappers | **Not applicable**: no file I/O in the library; callers supply `std.Io.Reader`/`Writer` and our one-shots cover the buffer case. |
| `functable.c`, `cpu_features.c` | Runtime dispatch over the SIMD variants | **Not needed for now**: the fleet builds native targets, so a comptime `crc` feature gate reaches the hardware. A baseline build gets the table kernel; the org's `arch` pattern would be the way to add runtime dispatch if portable binaries matter. |

## What changed from this survey

`src/internal/crc32.zig`: on aarch64 with the `crc` feature, `foldRaw` calls
`foldRawHw`, one `crc32x` per eight-byte little-endian word and a sized
`crc32w`/`crc32h`/`crc32b` tail; the state convention is the same raw
complemented state the tables use. Elsewhere the existing slice-by-16
`foldRawSoftware` runs. The comptime table checks call the software path
directly, and tests check hardware, software, and `std.hash.crc` agree across
a length sweep and incremental splits. A cross-check on x86_64 and
aarch64-macos compiles the software path without analyzing the aarch64 asm.

Numbers and method: `docs/slop/results/gzip-crc-hw-20261228.md`.
