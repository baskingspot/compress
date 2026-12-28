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
| `arch/x86/crc32_pclmulqdq_tpl.h` (and VPCLMUL/Chorba) | PCLMULQDQ folding for the same CRC-32 | **Taken (128-bit path)**: x86's SSE4.2 `crc32` instruction is Castagnoli, not this polynomial. `src/internal/crc32.zig` folds 64-byte blocks through four PCLMUL accumulators with the zlib-ng constants and Barrett reduction, handling the under-16 tail through the tables instead of zlib-ng's SSSE3 byte shuffle. Verified against std under `qemu-x86_64`; no x86 box here, so the fleet must measure it. |
| `arch/*/adler32_*` (SSSE3, SSE4.2, AVX2, AVX512/VNNI, NEON, dotprod, VSX, ...) | Wide Adler-32 kernels | **Taken (lane shape)**: `src/zlib/adler32.zig` now folds 32-byte chunks into 22-chunk (704-byte) u16-lane flushes, widening and reducing once per flush; the per-32-byte inner loop is half the instruction count of the old 16-byte u32 lanes on both AVX2 and NEON codegen. Measured on Neoverse V3 (`zlib-adler-wide-20261228.md`); no x86 measurement locally. |
| `arch/*/compare256_*`, `compare256_c.c` | 256-byte SIMD longest-match compare | **Taken (AVX2 path)**: `Window.matchLength` in `src/flate/encode.zig` compares 32 bytes per step with a vector equality mask when the target has AVX2; aarch64 keeps the measured-faster 8-byte scalar loop. Verified under `qemu-x86_64`; level-6 output stays byte-pinned to klauspost. No x86 measurement locally. |
| `arch/*/chunkset_*`, `chunkset_tpl.h` | SSE2/SSSE3/AVX2/NEON match copies for inflate | **Not needed**: our inflate fast path copies 16 or 8 bytes past the match into free window and beats zlib-ng on all seven fleet targets (flate decode zc/zlib-ng 0.52-0.85, `m3-fleet-20261010.md`). An earlier pattern-copy attempt measured slower on RGBA (`flate-packed-entries-20261102.md`). |
| `arch/*/slide_hash_*` | SIMD window hash-table rebasing | **Not applicable**: our finder tables hold absolute wrapping positions and never slide; the `Writer` rebases only its buffer (`src/flate/AGENTS.md`, "Writer layout"). |
| `deflate_quick.c` | Level 1: fixed-Huffman, head-only hash, no skip heuristic | **No gain**: our level 1 is already 3-4x faster on the fleet (flate compress zc/zlib-ng 0.25-0.35) and fixed-only as zlib-ng's is. |
| `deflate_fast/slow/medium.c`, `deflate_medium_tpl.h` | zlib/zlib-ng hash-chain and lazy classes | **No**: different byte output and different level curves. Our level 6 is byte-pinned to klauspost/compress; levels 7/9 are original (`src/flate/AGENTS.md`). Their speed advantage on literal-heavy shapes (level 6 2.3-3.1x behind zlib-ng on text/html/rle, `encoder-seats-fleet-20261017.md`) comes from the whole emitter/parser design and cannot be copied without breaking the pin. |
| `deflate_rle.c`, `deflate_huff.c`, `deflate_stored.c` | `Z_RLE`, `Z_HUFFMAN_ONLY`, `Z_FIXED` strategies | **Feature gap, not a port**: our `flate.encode.Strategy` is `{ default, filtered }` and `Level` is `{1,6,7,9}`. PR #2599 (four-byte run check in `deflate_rle.c`) was assessed and rejected for that reason. If an RLE strategy is ever added, its check is a small port. |
| `inflate.c`, `inffast.c`, `inftrees.c` | The inflate loop and table builder | **No**: our decoder is faster than zlib-ng's on every fleet target; the packed 32-bit table entries and fast-symbol loop already did this job (`flate-fast-inflate-20261101.md`, `flate-packed-entries-20261102.md`). |
| `crc32_copy_*` (COPY mode inside the CRC kernels) | Fused copy+CRC during inflate | **Taken (one-shot)**: `foldCopyRaw` stores while folding (`crc32x` per word with a 32-byte block copy on aarch64, PCLMUL vector stores on x86), and the one-shot container decoder copies through a checksum writer instead of arming the window-fill hook. 5-11% faster gzip decode on Neoverse V3 (`gzip-crc-copy-20261228.md`). Streaming `Reader` keeps the hook because the caller performs the copy. |
| `crc32_chorba*`, `crc32_braid*` | Table-driven software CRC alternatives | **Low value here**: aarch64 now uses instructions; the x86 gap needs PCLMUL, not a different table loop. Could help non-hardware targets (s390x) but no measured need. |
| `gzlib.c`, `gzread.c`, `gzwrite.c`, `compress.c`, `uncompr.c` | gzFile I/O and convenience wrappers | **Not applicable**: no file I/O in the library; callers supply `std.Io.Reader`/`Writer` and our one-shots cover the buffer case. |
| `functable.c`, `cpu_features.c` | Runtime dispatch over the SIMD variants | **Not needed for now**: the fleet builds native targets, so a comptime `crc` feature gate reaches the hardware. A baseline build gets the table kernel; the org's `arch` pattern would be the way to add runtime dispatch if portable binaries matter. |

## What changed from this survey

- `src/internal/crc32.zig`: aarch64 `crc32x/b/h/w` (first pass,
  `gzip-crc-hw-20261228.md`), then the x86 PCLMULQDQ 128-bit fold and
  `foldCopyRaw` fused copy-and-fold. The comptime table checks call the
  software path directly; tests check hardware, software, and `std.hash.crc`
  agree across length sweeps, incremental splits, and the copy form, on
  aarch64 natively and x86_64 under `qemu-x86_64`.
- `src/zlib/adler32.zig`: 32-byte u16-lane flushes (`zlib-adler-wide-20261228.md`).
- `src/flate/encode.zig`: AVX2 32-byte `matchLength` on x86; scalar 8-byte loop
  kept on aarch64 (local microbench: 7 ns vs 10 ns on a 258-byte match).
- `src/internal/container.zig` + `gzip/crc32.zig`: one-shot decode writer that
  copies and folds in one pass (`gzip-crc-copy-20261228.md`).
