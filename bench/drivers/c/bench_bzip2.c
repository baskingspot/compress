/* The bzip2 arm (bench/README.md): the pinned libbzip2 1.0.8, the native
 * reference, using its one-shot buff-to-buff entry points at level 9 (the
 * CLI and library default, the class the zc one-shot measures). The rows
 * compare against the zc arm's `bzip2/...` rows
 * (bench/zig/bench_compress.zig), over the corpus's `.bz2` reference
 * streams (the pinned bzip2 CLI at `-9`).
 *
 * `BZ2_bzBuffToBuffCompress(9, 0, 0)` and `BZ2_bzBuffToBuffDecompress` own
 * their stream state per call: the buff-to-buff API is the reference
 * library's documented one-shot and has no reusable context handle, so
 * impl_setup/impl_teardown hold nothing.
 *
 * Build defines: CBENCH_TARGET (triple string), CBENCH_CPU, ZIG_VERSION,
 * COMPETITOR_VERSION.
 */
#include <stdlib.h>
#include <string.h>

#include <bzlib.h>

#define ARM "bzip2"
#define IMPL "bzip2"
#define TOOL "bzip2"
#define CBENCH_CODECS {"bzip2"}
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
    (void)codec; /* one codec: the bzip2 stream */
    unsigned int dest_len = (unsigned int)out_cap;
    int ret = BZ2_bzBuffToBuffCompress((char *)out, &dest_len, (char *)in,
                                       (unsigned int)in_len, 9, 0, 0);
    if (ret != BZ_OK) return 0;
    return dest_len;
}

static size_t impl_decompress(const char *codec, const unsigned char *in, size_t in_len,
                              unsigned char *out, size_t out_cap)
{
    (void)codec; /* one codec: the bzip2 stream */
    unsigned int dest_len = (unsigned int)out_cap;
    int ret = BZ2_bzBuffToBuffDecompress((char *)out, &dest_len, (char *)in,
                                         (unsigned int)in_len, 0, 0);
    if (ret != BZ_OK) return 0;
    return dest_len;
}

#include "cbench.h"
