/* The liblzma arm (bench/README.md): the pinned xz 5.8.5 liblzma, the
 * native reference, using `lzma_easy_buffer_encode` at preset 1 with CRC-64
 * (the `xz -1` fast-mode class the zc xz one-shot measures) and
 * `lzma_stream_buffer_decode`. The rows compare against the zc arm's
 * `xz/...` rows (bench/zig/bench_compress.zig), over the corpus's `.xz`
 * reference streams (the pinned xz CLI at `-1`).
 *
 * 5.8.5 is the pin because 5.8.4 has the LZMA2 encoder corruption bug
 * (GHSA-vhhh-g38j-pr8q). The buffered encode/decode entry points own their
 * stream state per call (liblzma has no reusable context handle for them),
 * so impl_setup/impl_teardown hold nothing.
 *
 * Build defines: CBENCH_TARGET (triple string), CBENCH_CPU, ZIG_VERSION,
 * COMPETITOR_VERSION.
 */
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include <lzma.h>

#define ARM "liblzma"
#define IMPL "liblzma"
#define TOOL "xz"
#define CBENCH_CODECS {"xz"}
#define CBENCH_CODEC_COUNT 1

static void impl_setup(void)
{
}

static void impl_teardown(void)
{
}

static size_t impl_compress(const char *codec, const unsigned char *in, size_t in_len,
                            unsigned char *out, size_t out_cap)
{
    (void)codec; /* one codec: the .xz stream */
    size_t out_pos = 0;
    lzma_ret ret = lzma_easy_buffer_encode(1, LZMA_CHECK_CRC64, NULL, in, in_len,
                                           out, &out_pos, out_cap);
    if (ret != LZMA_OK) return 0;
    return out_pos;
}

static size_t impl_decompress(const char *codec, const unsigned char *in, size_t in_len,
                              unsigned char *out, size_t out_cap)
{
    (void)codec; /* one codec: the .xz stream */
    uint64_t memlimit = UINT64_MAX;
    size_t in_pos = 0;
    size_t out_pos = 0;
    lzma_ret ret = lzma_stream_buffer_decode(&memlimit, 0, NULL, in, &in_pos, in_len,
                                             out, &out_pos, out_cap);
    if (ret != LZMA_OK) return 0;
    return out_pos;
}

#include "cbench.h"
