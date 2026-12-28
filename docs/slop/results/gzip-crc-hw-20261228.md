# gzip hardware CRC-32 on aarch64, 2026-12-28

Run id: `local-20261228-gzip-crc`.

`src/internal/crc32.zig` used slice-by-16 tables on every target. An aarch64
target with the `crc` feature now folds eight-byte words with `crc32x` and a
sized tail; other targets keep the tables. The kernel is shared by gzip and
xz, and the checksum stays behind the existing `foldRaw`/`crc32` interface.
Output bytes are unchanged.

Method: `zig build bench -- --filter=Gzip --benchtime=100ms --count=10`,
pinned to core 3, ReleaseFast, before and after the kernel change. Host:
aarch64-linux-gnu, Neoverse V3; Zig 0.17.1. Local numbers are not claims.
The `GzipRatio` rows are unchanged controls.

## benchstat, sec/op (negative is faster)

| Row | Base | New | Change |
| --- | ---: | ---: | ---: |
| GzipCompress/32K/text | 11.49 µs | 5.03 µs | -56.3% |
| GzipCompress/32K/random | 150.4 µs | 144.6 µs | -3.8% |
| GzipCompress/32K/html | 11.50 µs | 5.05 µs | -56.1% |
| GzipCompress/32K/rle | 13.03 µs | 4.68 µs | -64.1% |
| GzipCompress/32K/mixed | 151.6 µs | 148.4 µs | -2.1% |
| GzipCompress/64K/text | 22.03 µs | 10.59 µs | -51.9% |
| GzipCompress/64K/random | 304.3 µs | 295.0 µs | -3.1% |
| GzipCompress/64K/html | 22.11 µs | 10.49 µs | -52.6% |
| GzipCompress/64K/rle | 23.63 µs | 10.65 µs | -54.9% |
| GzipCompress/64K/mixed | 304.0 µs | 299.0 µs | -1.6% |
| GzipDecompress/32K/text | 11.97 µs | 5.54 µs | -53.8% |
| GzipDecompress/32K/random | 8.80 µs | 2.08 µs | -76.4% |
| GzipDecompress/32K/html | 10.86 µs | 4.43 µs | -59.2% |
| GzipDecompress/32K/rle | 9.99 µs | 2.83 µs | -71.7% |
| GzipDecompress/32K/mixed | 8.83 µs | 2.08 µs | -76.4% |
| GzipDecompress/64K/text | 24.50 µs | 11.42 µs | -53.4% |
| GzipDecompress/64K/random | 18.18 µs | 4.73 µs | -74.0% |
| GzipDecompress/64K/html | 22.33 µs | 9.23 µs | -58.7% |
| GzipDecompress/64K/rle | 20.56 µs | 6.06 µs | -70.5% |
| GzipDecompress/64K/mixed | 18.17 µs | 4.72 µs | -74.0% |

benchstat geomean: -42.18% time, +127.56% throughput (the geomean includes
the unchanged `GzipRatio` rows). Every changed row is p = 0.000, n = 10.
Compress rows gain where the CRC-32 was a large share of the work (the
compressible shapes); random and mixed compress are dominated by deflate
work. The fleet's gzip decode gap to zlib-ng (`m3-fleet-20261010.md`) had
the same cause: zlib-ng uses the ARMv8 CRC32 instructions on these hosts.
x86's SSE4.2 crc32 instruction is Castagnoli, so the x86 hardware path uses
PCLMULQDQ folding instead; the x86 PCLMUL fold and the fused copy follow in
`gzip-crc-copy-20261228.md`.
