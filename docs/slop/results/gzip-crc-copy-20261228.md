# gzip fused CRC copy, 2026-12-28

Run id: `local-20261228-gzip-crc-copy`.

The one-shot container decoder armed flate's checksum hook on window fill,
then copied the window to the caller: two reads of each decoded byte. It now
parses the header, leaves the hook off, and `streamRemaining` writes through a
checksum writer whose `drain` calls `foldCopyRaw`: on aarch64 a 32-byte block
copy followed by four `crc32x` instructions, on x86 PCLMULDQ fold vectors
stored as they fold. Streaming `Reader` still uses the window-fill hook
because the caller does the copy.

Method: `zig build bench -- --filter=Gzip --benchtime=100ms --count=10`,
pinned to core 3, ReleaseFast, against the same tree with the hook and plain
copy (`gzip-crc-hw-20261228.md`). Host: aarch64-linux-gnu, Neoverse V3; Zig
0.17.1. Local numbers are not claims.

| Row | Base | New | Change |
| --- | ---: | ---: | ---: |
| GzipDecompress/32K/text | 5.535 µs | 5.222 µs | -5.66% |
| GzipDecompress/32K/random | 2.079 µs | 1.909 µs | -8.18% |
| GzipDecompress/32K/html | 4.429 µs | 4.118 µs | -7.02% |
| GzipDecompress/32K/rle | 2.831 µs | 2.555 µs | -9.77% |
| GzipDecompress/32K/mixed | 2.080 µs | 1.916 µs | -7.91% |
| GzipDecompress/64K/text | 11.42 µs | 10.81 µs | -5.32% |
| GzipDecompress/64K/random | 4.725 µs | 4.249 µs | -10.07% |
| GzipDecompress/64K/html | 9.232 µs | 8.609 µs | -6.74% |
| GzipDecompress/64K/rle | 6.061 µs | 5.400 µs | -10.90% |
| GzipDecompress/64K/mixed | 4.723 µs | 4.253 µs | -9.96% |

benchstat geomean over the Gzip rows: -4.89% time, +7.76% throughput; every
decode row is p = 0.000, n = 10. The first version of the aarch64 loop stored
one 8-byte word per `crc32x` and measured 8-34% slower than the separate copy;
the 32-byte block store fixed it. The zlib container uses the same writer path
with a plain copy plus Adler-32 fold (geomean 0.01% change).

Cumulative against the pre-hardware-CRC base (`gzip-crc-hw`): gzip decode is
1.9-4.3x faster, compress on compressible shapes 2.1-2.8x faster. x86 PCLMUL
and the fused copy path there were verified against `std.hash.crc` under
`qemu-x86_64`; no local x86 timing.
