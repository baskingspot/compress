/* lz4-c: the pinned liblz4 v1.10.0 C seat behind `just lz4-oracle`.
 *
 * Commands (stdin to stdout, binary):
 *   lz4-c block-hc <level>
 *   lz4-c frame-encode <level> <bsid> <linked> <block-crc> <content-crc> <store-size>
 *   lz4-c frame-decode
 *
 * `block-hc` calls LZ4_compress_HC with a LZ4_compressBound destination.
 * `frame-encode` calls LZ4F_compressFrame with explicit preferences matching
 * the options lz4.encode.Options carries. `frame-decode` walks every standard
 * frame and skippable frame in stdin with LZ4F_decompress, failing on a
 * truncated, malformed, or trailing non-frame input.
 *
 * Exit 0 on success, 1 on a codec error, 2 on a usage error.
 */
#include <lz4.h>
#include <lz4frame.h>
#include <lz4hc.h>

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void fail(const char *message) {
    fprintf(stderr, "lz4-c: %s\n", message);
    exit(1);
}

static int parse_uint(const char *text, int limit) {
    char *end = NULL;
    errno = 0;
    long value = strtol(text, &end, 10);
    if (errno != 0 || end == text || *end != '\0' || value < 0 || value > limit) {
        fprintf(stderr, "lz4-c: bad numeric argument '%s'\n", text);
        exit(2);
    }
    return (int)value;
}

static unsigned char *read_stdin(size_t *length) {
    size_t capacity = 64 * 1024;
    size_t size = 0;
    unsigned char *buffer = malloc(capacity);
    if (buffer == NULL) fail("out of memory");
    for (;;) {
        if (size == capacity) {
            if (capacity > ((size_t)1 << 30)) fail("input too large");
            capacity *= 2;
            unsigned char *grown = realloc(buffer, capacity);
            if (grown == NULL) {
                free(buffer);
                fail("out of memory");
            }
            buffer = grown;
        }
        size_t n = fread(buffer + size, 1, capacity - size, stdin);
        size += n;
        if (n == 0) {
            if (ferror(stdin)) {
                free(buffer);
                fail("read stdin failed");
            }
            break;
        }
    }
    *length = size;
    return buffer;
}

static void write_stdout(const unsigned char *bytes, size_t length) {
    if (length != 0 && fwrite(bytes, 1, length, stdout) != length) {
        fail("write stdout failed");
    }
}

static void cmd_block_hc(int level) {
    size_t length = 0;
    unsigned char *source = read_stdin(&length);
    if (length > (size_t)INT32_MAX) {
        free(source);
        fail("input too large");
    }
    int bound = LZ4_compressBound((int)length);
    if (bound <= 0) {
        free(source);
        fail("input too large");
    }
    unsigned char *target = malloc((size_t)bound);
    if (target == NULL) {
        free(source);
        fail("out of memory");
    }
    int written = LZ4_compress_HC(
        (const char *)source,
        (char *)target,
        (int)length,
        bound,
        level
    );
    if (written <= 0) {
        free(source);
        free(target);
        fail("LZ4_compress_HC failed");
    }
    write_stdout(target, (size_t)written);
    free(source);
    free(target);
}

static void cmd_frame_encode(
    int level,
    int bsid,
    int linked,
    int block_crc,
    int content_crc,
    int store_size
) {
    if (bsid < 4 || bsid > 7) fail("bad block size id");
    size_t length = 0;
    unsigned char *source = read_stdin(&length);
    LZ4F_preferences_t prefs;
    memset(&prefs, 0, sizeof(prefs));
    prefs.frameInfo.blockSizeID = (LZ4F_blockSizeID_t)bsid;
    prefs.frameInfo.blockMode = linked ? LZ4F_blockLinked : LZ4F_blockIndependent;
    prefs.frameInfo.blockChecksumFlag =
        block_crc ? LZ4F_blockChecksumEnabled : LZ4F_noBlockChecksum;
    prefs.frameInfo.contentChecksumFlag =
        content_crc ? LZ4F_contentChecksumEnabled : LZ4F_noContentChecksum;
    prefs.frameInfo.frameType = LZ4F_frame;
    /* Any nonzero preference is overwritten with the actual source size by
     * LZ4F_compressFrame; a zero-length source therefore omits the field. */
    prefs.frameInfo.contentSize = (store_size && length != 0) ? 1 : 0;
    prefs.compressionLevel = level;
    prefs.autoFlush = 1;

    size_t capacity = LZ4F_compressFrameBound(length, &prefs);
    unsigned char *target = malloc(capacity == 0 ? 1 : capacity);
    if (target == NULL) {
        free(source);
        fail("out of memory");
    }
    size_t result = LZ4F_compressFrame(target, capacity, source, length, &prefs);
    if (LZ4F_isError(result)) {
        free(source);
        free(target);
        fail(LZ4F_getErrorName(result));
    }
    write_stdout(target, result);
    free(source);
    free(target);
}

static void cmd_frame_decode(void) {
    size_t length = 0;
    unsigned char *input = read_stdin(&length);
    if (length == 0) {
        free(input);
        fail("empty input");
    }
    LZ4F_dctx *dctx = NULL;
    size_t created = LZ4F_createDecompressionContext(&dctx, LZ4F_VERSION);
    if (LZ4F_isError(created)) {
        free(input);
        fail("create decompression context failed");
    }
    size_t position = 0;
    size_t hint = 1;
    unsigned char output[64 * 1024];
    while (position < length) {
        size_t destination_size = sizeof(output);
        size_t source_size = length - position;
        hint = LZ4F_decompress(
            dctx,
            output,
            &destination_size,
            input + position,
            &source_size,
            NULL
        );
        if (LZ4F_isError(hint)) {
            LZ4F_freeDecompressionContext(dctx);
            free(input);
            fail(LZ4F_getErrorName(hint));
        }
        write_stdout(output, destination_size);
        position += source_size;
        if (hint == 0) {
            if (position == length) break;
            LZ4F_resetDecompressionContext(dctx);
        } else if (source_size == 0 && destination_size == 0) {
            LZ4F_freeDecompressionContext(dctx);
            free(input);
            fail("truncated frame");
        }
    }
    LZ4F_freeDecompressionContext(dctx);
    free(input);
    if (hint != 0) fail("truncated frame");
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: lz4-c block-hc <level>\n");
        fprintf(stderr, "       lz4-c frame-encode <level> <bsid> <linked> <block-crc>"
                        " <content-crc> <store-size>\n");
        fprintf(stderr, "       lz4-c frame-decode\n");
        return 2;
    }
    if (strcmp(argv[1], "block-hc") == 0) {
        if (argc != 3) return 2;
        cmd_block_hc(parse_uint(argv[2], 12));
        return 0;
    }
    if (strcmp(argv[1], "frame-encode") == 0) {
        if (argc != 8) return 2;
        cmd_frame_encode(
            parse_uint(argv[2], 12),
            parse_uint(argv[3], 7),
            parse_uint(argv[4], 1),
            parse_uint(argv[5], 1),
            parse_uint(argv[6], 1),
            parse_uint(argv[7], 1)
        );
        return 0;
    }
    if (strcmp(argv[1], "frame-decode") == 0) {
        if (argc != 2) return 2;
        cmd_frame_decode();
        return 0;
    }
    fprintf(stderr, "lz4-c: unknown command '%s'\n", argv[1]);
    return 2;
}
