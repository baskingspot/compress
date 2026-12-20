/* The liblz4 arm (bench/README.md): the pinned lz4/lz4 v1.10.0 frame API,
 * the native reference. The rows compare against the zc arm's `lz4/...` rows
 * (bench/zig/bench_compress.zig), over the corpus's `.lz4` reference frames
 * (the pinned lz4 CLI at level 1).
 *
 * The encode row is `LZ4F_compressFrame` with the zc one-shot's default frame
 * class made explicit: level 1 (fast mode), 64 KiB block max, independent
 * blocks, content checksum on, no block checksum, and the content size in the
 * header (zc's one-shot stores it by default; `LZ4F_compressFrame` fills any
 * nonzero value in with `srcSize`). The decode row is an `LZ4F_decompress`
 * loop over the whole blob with a reused `LZ4F_dctx`; the context is reset
 * per stream and the one-shot `LZ4F_decompress` wrapper (which allocates a
 * context per call) is not used, so the timed loop is the codec alone.
 *
 * Build defines: CBENCH_TARGET (triple string), CBENCH_CPU, ZIG_VERSION,
 * COMPETITOR_VERSION.
 */
#include <stdlib.h>
#include <string.h>

#include <lz4frame.h>

#define ARM "liblz4"
#define IMPL "liblz4"
#define TOOL "lz4"
#define CBENCH_CODECS {"lz4"}
#define CBENCH_CODEC_COUNT 1

/* Owned by impl_setup/impl_teardown; reused across every decompression. */
static LZ4F_dctx *dctx;

static void impl_setup(void)
{
    dctx = NULL;
    if (LZ4F_isError(LZ4F_createDecompressionContext(&dctx, LZ4F_VERSION)) || !dctx) exit(1);
}

static void impl_teardown(void)
{
    if (dctx) LZ4F_freeDecompressionContext(dctx);
    dctx = NULL;
}

static size_t impl_compress(const char *codec, const unsigned char *in, size_t in_len,
                            unsigned char *out, size_t out_cap)
{
    (void)codec; /* one codec: the lz4 frame */
    LZ4F_preferences_t prefs;
    memset(&prefs, 0, sizeof prefs);
    prefs.compressionLevel = 1;
    prefs.frameInfo.blockSizeID = LZ4F_max64KB;
    prefs.frameInfo.blockMode = LZ4F_blockIndependent;
    prefs.frameInfo.contentChecksumFlag = LZ4F_contentChecksumEnabled;
    prefs.frameInfo.blockChecksumFlag = LZ4F_noBlockChecksum;
    /* zc's one-shot stores the content size by default (store_content_size);
     * LZ4F_compressFrame replaces any nonzero value with the real srcSize. */
    prefs.frameInfo.contentSize = in_len;
    size_t n = LZ4F_compressFrame(out, out_cap, in, in_len, &prefs);
    if (LZ4F_isError(n)) return 0;
    return n;
}

static size_t impl_decompress(const char *codec, const unsigned char *in, size_t in_len,
                              unsigned char *out, size_t out_cap)
{
    (void)codec; /* one codec: the lz4 frame */
    LZ4F_resetDecompressionContext(dctx);
    size_t src_pos = 0;
    size_t dst_pos = 0;
    for (;;) {
        size_t src_size = in_len - src_pos;
        size_t dst_size = out_cap - dst_pos;
        size_t hint = LZ4F_decompress(dctx, out + dst_pos, &dst_size, in + src_pos,
                                      &src_size, NULL);
        if (LZ4F_isError(hint)) return 0;
        src_pos += src_size;
        dst_pos += dst_size;
        /* 0 means the frame ended (EndMark and checksum consumed). */
        if (hint == 0) break;
        /* No input consumed and no output produced before the frame's end:
         * truncated or malformed input, never spin. */
        if (src_size == 0 && dst_size == 0) return 0;
    }
    return dst_pos;
}

#include "cbench.h"
