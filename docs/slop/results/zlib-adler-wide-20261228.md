# zlib Adler-32 32-byte lane kernel, 2026-12-28

Run id: `local-20261228-zlib-adler-wide`.

`src/zlib/adler32.zig` folded 16-byte chunks into 16 u32 lanes. It now folds
32-byte chunks into 32 u16 lanes and flushes at 22 chunks (704 bytes): sum and
prefix sum are two u16 adds per chunk, and the u32 widening, weighted sum, and
modulo run once per flush. The 704-byte bound keeps the u16 prefix lane under
65,535 for all-0xff input. Output is unchanged.

Method: `zig build bench -- --filter=Zlib --benchtime=100ms --count=10`,
pinned to core 3, ReleaseFast, before and after. Host: aarch64-linux-gnu,
Neoverse V3; Zig 0.17.1. Local numbers are not claims.

| Row | Base | New | Change |
| --- | ---: | ---: | ---: |
| ZlibCompress/32K/text | 5.591 µs | 4.705 µs | -15.85% |
| ZlibCompress/32K/random | 151.2 µs | 143.5 µs | -5.08% |
| ZlibCompress/32K/html | 5.604 µs | 4.715 µs | -15.86% |
| ZlibCompress/32K/rle | 5.259 µs | 4.369 µs | -16.92% |
| ZlibCompress/32K/mixed | 148.2 µs | 141.9 µs | -4.24% |
| ZlibCompress/64K/text | 10.21 µs | 8.44 µs | -17.42% |
| ZlibCompress/64K/random | 297.3 µs | 291.7 µs | -1.91% |
| ZlibCompress/64K/html | 10.23 µs | 8.46 µs | -17.34% |
| ZlibCompress/64K/rle | 9.765 µs | 8.019 µs | -17.89% |
| ZlibCompress/64K/mixed | 296.7 µs | 288.3 µs | -2.81% |
| ZlibDecompress/32K/text | 6.080 µs | 5.247 µs | -13.71% |
| ZlibDecompress/32K/random | 2.602 µs | 1.788 µs | -31.27% |
| ZlibDecompress/32K/html | 5.008 µs | 4.167 µs | -16.79% |
| ZlibDecompress/32K/rle | 3.412 µs | 2.531 µs | -25.84% |
| ZlibDecompress/32K/mixed | 2.613 µs | 1.795 µs | -31.32% |
| ZlibDecompress/64K/text | 12.61 µs | 10.86 µs | -13.86% |
| ZlibDecompress/64K/random | 5.808 µs | 4.161 µs | -28.37% |
| ZlibDecompress/64K/html | 10.42 µs | 8.67 µs | -16.82% |
| ZlibDecompress/64K/rle | 7.177 µs | 5.348 µs | -25.49% |
| ZlibDecompress/64K/mixed | 5.808 µs | 4.159 µs | -28.39% |

benchstat geomean: -12.27% time, +21.72% throughput. Every row is p = 0.000,
n = 10; `ZlibRatio` rows are unchanged controls. The x86 AVX2 lowering of the
same lanes has half the per-32-byte inner-loop instructions of the old kernel;
no x86 host was available for a local benchstat run.
