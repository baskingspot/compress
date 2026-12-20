# The codec expansion's fleet run: nine codecs and three new arms

Runs: `bench-results/20261220T183532Z-codec-expansion` (six targets) and
`bench-results/20261220T194107Z-codec-expansion-c7a` (the c7a rerun); both are
local and gitignored, and this file plus `scorecard-2026-12-20.json` are the
durable record. 7/7 targets, 10 arms plus the A/A control, `rounds=5`,
standard suite, no `--keep-raw`. 11,424 comparison rows, 1,632 per target;
12-21 outlier rounds per target flagged and retained; A/A geomeans 0.997-1.001
by codec and direction; the 95th-percentile |log A/A ratio| noise floors are
0.49-0.53% for compress and 0.76-0.81% for decompress. The tree is
`6bfdbee6` (the `zc` arm records `WORKTREE` because the harness builds the
worktree; the manifest git head pins the commit), toolchain `zig 0.17.1`.

The first c7a attempt in the main run failed after round 1 on an SSH exit 255
mid-round; the box was alive and answered, so c7a was rerun alone with the
same suite. `scorecard.py` now takes several same-date runs and merges their
observations, and skips a target whose summary entry is an error.

The corpus anchor gained `.lz4`, `.bz2`, and `.xz` reference blobs (160 files
in `bench/corpus/SHA256SUMS`), and the corpus-hash gate passed on every round
of both runs. The new rows are one per codec in both directions:
`lz4/...` is the frame at level 1, `bzip2/...` is level 9, `xz/...` is level 1.
The new arms are liblz4 v1.10.0 (`LZ4F_compressFrame` / `LZ4F_decompress` over
a reused context), libbzip2 1.0.8 (`BZ2_bzBuffToBuffCompress` /
`BZ2_bzBuffToBuffDecompress` at level 9), and liblzma 5.8.5
(`lzma_easy_buffer_encode` / `lzma_stream_buffer_decode` at preset 1, CRC-64).

## The nine codecs, 64 KiB medians (GB/s)

Median across the eight corpus shapes and seven targets, from the scorecard:

| codec (class) | encode | decode |
|---|---|---|
| snappy blocks | 20.03 | 8.62 |
| lz4 frame level 1 | 3.20 | 3.41 |
| flate level 1 | 0.34 | 11.93 |
| gzip level 1 | 0.31 | 2.03 |
| zlib level 1 | 0.33 | 4.86 |
| zstd level 1 | 4.83 | 10.02 |
| brotli q3 | 0.11 | 10.90 |
| xz level 1 | 0.02 | 1.42 |
| bzip2 level 9 | 0.01 | 0.07 |

The input's shape moves each median by 6x (lz4 decode) to 300x (flate decode);
the lowest shape median is the random blobs on every row.

## The new arms: zc time ÷ arm time, median by target

Lower is zc faster; the table cell is the median over the eight shapes at
64 KiB, `compress / decompress`:

| target | zc ÷ liblz4 | zc ÷ libbzip2 | zc ÷ liblzma |
|---|---|---|---|
| c7a | 1.03 / 1.04 | 0.89 / 0.64 | 0.49 / 0.67 |
| c7g | 1.14 / 1.02 | 0.89 / 0.75 | 0.65 / 0.27 |
| c7i | 1.05 / 0.99 | 0.95 / 0.76 | 0.68 / 1.44 |
| c8a | 1.22 / 1.07 | 1.02 / 0.73 | 0.64 / 1.54 |
| c8g | 1.07 / 1.01 | 0.90 / 0.94 | 0.64 / 0.39 |
| c8i | 1.03 / 0.98 | 0.94 / 0.78 | 0.71 / 1.45 |
| c9g | 1.08 / 1.01 | 0.90 / 0.94 | 0.59 / 0.40 |

- **lz4**: compress is 3-22% behind liblz4's frame encoder and decode is
  within 7% either way. Both sides use independent 64 KiB blocks with a
  content checksum, and the arm stores the content size the way ours does.
- **bzip2**: faster than libbzip2 on compress on six of seven targets (c8a
  compress is 2% behind, 1.02) and on decode on all seven, up to 36% faster on
  decode (c7a).
- **xz**: compress is 29-51% faster than liblzma preset 1 on every target. Decode
  splits by target: ours leads on ARM (c7g 0.27, c8g 0.39, c9g 0.40), liblzma
  leads on the Intel targets and c8a (1.44-1.54), and c7a sits at 0.67.
  The liblzma and libbzip2 arms call the libraries' one-shot buffer entry
  points, which allocate and initialize their state per call; there is no
  reusable handle exposed at that level (`bench/AGENTS.md`). The row measures
  the documented one-shot API, not a pre-initialized codec context. The
  liblz4 arm runs `LZ4F_compressFrame` per call and reuses its `LZ4F_dctx`
  for decode.

## The older rows

The other six codecs' rows and their arms (klauspost, libdeflate, zlib-ng,
google/snappy, zstd-c, brotli-c) are unchanged in shape and class from the
2026-10-17 scorecard. Do not diff the two scorecards: the toolchain moved
from 0.16.0 to 0.17.1 and the trees differ by the whole expansion.
