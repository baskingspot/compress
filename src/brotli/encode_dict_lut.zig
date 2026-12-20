//! The reference encoder's full static-dictionary search (RFC 7932 §8): the
//! 32,768-bucket, 31,705-entry `DictWord` LUT and its transform-branch walk
//! (`BrotliFindAllStaticDictionaryMatches`). Used by the optimal-parse
//! qualities' `H10` hasher.
//!
//! Ported from google/brotli v1.2.1 `c/enc/static_dict.c`,
//! `c/enc/static_dict_lut.h`, and `c/enc/encoder_dict.c`. The table is
//! generated from the shipped dictionary by
//! `scripts/brotli_encoder_static_lut_gen.py` and matched
//! `c/enc/static_dict_lut_inc.h` byte for byte at landing.
//!
//! Format: docs/specs/rfc7932-brotli.txt. Attribution: THIRD_PARTY.md.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const fixtures = @import("fixtures");

const common = @import("common.zig");
const dictionary = @import("dictionary.zig");
const data = @import("dictionary_data.zig");
const generated = @import("encode_dict_lut_data.zig");
const hasher = @import("encode_hasher.zig");

/// The reference's `BROTLI_MAX_STATIC_DICTIONARY_MATCH_LEN`.
pub const max_match_len = 37;
/// The reference's `kInvalidMatch`.
pub const invalid_match: u32 = 0x0FFF_FFFF;

/// The generated table blob: 32,768 little-endian `u16` bucket offsets, then
/// 31,705 `{len, transform, idx}` entries (4 bytes each; the high bit of
/// `len` marks the last entry of a bucket).
const blob = fixtures.encode_dict_lut_bin;

comptime {
    if (blob.len != generated.blob_len) {
        @compileError("encode_dict_lut fixture does not match the generated blob length");
    }
    if (blob.len != 32768 * 2 + 31705 * 4) {
        @compileError("encode_dict_lut blob has the wrong shape");
    }
}

/// §8's DOFFSET: the byte offset of each word length's sequence in DICT.
const dict_offsets: [25]u32 = blk: {
    var offsets: [25]u32 = @splat(0);
    for (0..24) |length| {
        const nwords: u32 = if (length < 4) 0 else @as(u32, 1) << data.ndbits[length];
        offsets[length + 1] = offsets[length] + @as(u32, @intCast(length)) * nwords;
    }
    break :blk offsets;
};

const Word = struct {
    len: u8,
    transform: u8,
    idx: u16,
};

fn bucketOffset(bucket: usize) u16 {
    return common.readInt(u16, blob[generated.buckets_offset + bucket * 2 ..][0..2]);
}

fn wordAt(index: usize) Word {
    const off = generated.words_offset + index * generated.word_entry_bytes;
    return .{
        .len = blob[off],
        .transform = blob[off + 1],
        .idx = common.readInt(u16, blob[off + 2 ..][0..2]),
    };
}

/// The reference's `Hash15(data)`: the top 15 bits of the little-endian
/// four-byte prefix times `kHashMul32`.
fn hash15At(window: hasher.Window, position: usize) u32 {
    const h = window.load32(position) *% hasher.hash_mul32;
    return h >> (32 - 15);
}

/// The reference's `DictMatchLength`: the common prefix length of the
/// dictionary word and the input, capped at the word length and `maxlen`.
fn dictMatchLength(
    window: hasher.Window,
    position: usize,
    id: usize,
    len: usize,
    maxlen: usize,
) usize {
    const offset = @as(usize, dict_offsets[len]) + len * id;
    assert(offset + len <= dictionary.words.len);
    const word = dictionary.words[offset..][0..len];
    const limit = @min(len, maxlen);
    var matched: usize = 0;
    while (matched < limit) : (matched += 1) {
        if (window.get(position + matched) != word[matched]) break;
    }
    return matched;
}

/// The reference's `IsMatch`: does the dictionary entry (`len`, `transform`,
/// `idx`) match the input at `position` under `max_length` bytes?
fn isMatch(
    window: hasher.Window,
    position: usize,
    w_len: usize,
    w_transform: u8,
    w_idx: usize,
    max_length: usize,
) bool {
    if (w_len > max_length) return false;
    const offset = @as(usize, dict_offsets[w_len]) + w_len * w_idx;
    assert(offset + w_len <= dictionary.words.len);
    const dict = dictionary.words[offset..][0..w_len];
    if (w_transform == 0) {
        // Identity: the base dictionary word.
        var i: usize = 0;
        while (i < w_len) : (i += 1) {
            if (window.get(position + i) != dict[i]) return false;
        }
        return true;
    }
    if (w_transform == 10) {
        // Uppercase first; only ASCII lowercase words are in the LUT.
        if (!(dict[0] >= 'a' and dict[0] <= 'z')) return false;
        if ((dict[0] ^ 32) != window.get(position)) return false;
        var i: usize = 1;
        while (i < w_len) : (i += 1) {
            if (window.get(position + i) != dict[i]) return false;
        }
        return true;
    }
    // Uppercase all; only ASCII words are in the LUT.
    var i: usize = 0;
    while (i < w_len) : (i += 1) {
        const got = window.get(position + i);
        if (dict[i] >= 'a' and dict[i] <= 'z') {
            if ((dict[i] ^ 32) != got) return false;
        } else if (dict[i] != got) {
            return false;
        }
    }
    return true;
}

/// The reference's `AddMatch`: keep the smallest `(distance << 5) + len_code`
/// for a produced length.
fn addMatch(distance: usize, len: usize, len_code: usize, matches: *[max_match_len + 1]u32) void {
    assert(len <= max_match_len);
    const match: u32 = @truncate((distance << 5) + len_code);
    matches[len] = @min(matches[len], match);
}

/// Apply the transform branches for one bucket's `word` against the input at
/// `base` with the reference's suffix checks. Returns whether any match was
/// found.
fn matchIdentityWord(
    window: hasher.Window,
    base: usize,
    l: usize,
    n: usize,
    id: usize,
    min_length: usize,
    max_length: usize,
    matches: *[max_match_len + 1]u32,
) bool {
    var found = false;
    const matchlen = dictMatchLength(window, base, id, l, max_length);
    // Transform "" + IDENTITY + "".
    if (matchlen == l) {
        addMatch(id, l, l, matches);
        found = true;
    }
    // Transforms "" + OMIT_LAST_1 + "" and "" + OMIT_LAST_1 + "ing ".
    if (matchlen >= l - 1) {
        addMatch(id + 12 * n, l - 1, l, matches);
        if (l + 2 < max_length and
            window.get(base + l - 1) == 'i' and
            window.get(base + l) == 'n' and
            window.get(base + l + 1) == 'g' and
            window.get(base + l + 2) == ' ')
        {
            addMatch(id + 49 * n, l + 3, l, matches);
        }
        found = true;
    }
    // Transforms "" + OMIT_LAST_# + "" (# = 2..9).
    var minlen = min_length;
    if (l > 9) minlen = @max(minlen, l - 9);
    const maxlen = @min(matchlen, l - 2);
    if (maxlen >= minlen) {
        var len = minlen;
        while (len <= maxlen) : (len += 1) {
            const cut = l - len;
            const shift: u6 = @intCast(cut * 6);
            const transform_id = (cut << 2) +
                @as(usize, @intCast((cutoff_transforms_mask >> shift) & 0x3F));
            addMatch(id + transform_id * n, len, l, matches);
            found = true;
        }
    }
    if (matchlen < l or l + 6 >= max_length) return found;
    if (matchIdentitySuffix(window, base, l, n, id, matches)) found = true;
    return found;
}

/// The reference's `kCutoffTransforms` in `hash.h`.
const cutoff_transforms_mask: u64 = 0x071B520A_DA2D3200;

/// `AddMatch` for the identity-suffix branches, with the reference's
/// `l + extra` produced length.
fn addSuffixMatch(
    l: usize,
    n: usize,
    id: usize,
    transform_mult: usize,
    extra: usize,
    matches: *[max_match_len + 1]u32,
    found: *bool,
) void {
    if (l + extra > max_match_len) return;
    addMatch(id + transform_mult * n, l + extra, l, matches);
    found.* = true;
}

/// The reference's suffix branches for the identity transform: `s` points at
/// `base + l`; the caller proved `l + 6 < max_length`.
fn matchIdentitySuffix(
    window: hasher.Window,
    base: usize,
    l: usize,
    n: usize,
    id: usize,
    matches: *[max_match_len + 1]u32,
) bool {
    const s = base + l;
    const c0 = window.get(s);
    var found = false;
    if (c0 == ' ') {
        addSuffixMatch(l, n, id, 1, 1, matches, &found);
        if (window.get(s + 1) == 'a') {
            if (window.get(s + 2) == ' ') {
                addSuffixMatch(l, n, id, 28, 3, matches, &found);
            } else if (window.get(s + 2) == 's') {
                if (window.get(s + 3) == ' ') addSuffixMatch(l, n, id, 46, 4, matches, &found);
            } else if (window.get(s + 2) == 't') {
                if (window.get(s + 3) == ' ') addSuffixMatch(l, n, id, 60, 4, matches, &found);
            } else if (window.get(s + 2) == 'n') {
                if (window.get(s + 3) == 'd' and window.get(s + 4) == ' ') {
                    addSuffixMatch(l, n, id, 10, 5, matches, &found);
                }
            }
        } else if (window.get(s + 1) == 'b') {
            if (window.get(s + 2) == 'y' and window.get(s + 3) == ' ') {
                addSuffixMatch(l, n, id, 38, 4, matches, &found);
            }
        } else if (window.get(s + 1) == 'i') {
            if (window.get(s + 2) == 'n') {
                if (window.get(s + 3) == ' ') addSuffixMatch(l, n, id, 16, 4, matches, &found);
            } else if (window.get(s + 2) == 's') {
                if (window.get(s + 3) == ' ') addSuffixMatch(l, n, id, 47, 4, matches, &found);
            }
        } else if (window.get(s + 1) == 'f') {
            if (window.get(s + 2) == 'o') {
                if (window.get(s + 3) == 'r' and window.get(s + 4) == ' ') {
                    addSuffixMatch(l, n, id, 25, 5, matches, &found);
                }
            } else if (window.get(s + 2) == 'r') {
                if (window.get(s + 3) == 'o' and window.get(s + 4) == 'm' and
                    window.get(s + 5) == ' ')
                {
                    addSuffixMatch(l, n, id, 37, 6, matches, &found);
                }
            }
        } else if (window.get(s + 1) == 'o') {
            if (window.get(s + 2) == 'f') {
                if (window.get(s + 3) == ' ') addSuffixMatch(l, n, id, 8, 4, matches, &found);
            } else if (window.get(s + 2) == 'n') {
                if (window.get(s + 3) == ' ') addSuffixMatch(l, n, id, 45, 4, matches, &found);
            }
        } else if (window.get(s + 1) == 'n') {
            if (window.get(s + 2) == 'o' and window.get(s + 3) == 't' and
                window.get(s + 4) == ' ')
            {
                addSuffixMatch(l, n, id, 80, 5, matches, &found);
            }
        } else if (window.get(s + 1) == 't') {
            if (window.get(s + 2) == 'h') {
                if (window.get(s + 3) == 'e') {
                    if (window.get(s + 4) == ' ') {
                        addSuffixMatch(l, n, id, 5, 5, matches, &found);
                    }
                } else if (window.get(s + 3) == 'a') {
                    if (window.get(s + 4) == 't' and window.get(s + 5) == ' ') {
                        addSuffixMatch(l, n, id, 29, 6, matches, &found);
                    }
                }
            } else if (window.get(s + 2) == 'o') {
                if (window.get(s + 3) == ' ') addSuffixMatch(l, n, id, 17, 4, matches, &found);
            }
        } else if (window.get(s + 1) == 'w') {
            if (window.get(s + 2) == 'i' and window.get(s + 3) == 't' and
                window.get(s + 4) == 'h' and window.get(s + 5) == ' ')
            {
                addSuffixMatch(l, n, id, 35, 6, matches, &found);
            }
        }
    } else if (c0 == '"') {
        addSuffixMatch(l, n, id, 19, 1, matches, &found);
        if (window.get(s + 1) == '>') {
            addSuffixMatch(l, n, id, 21, 2, matches, &found);
        }
    } else if (c0 == '.') {
        addSuffixMatch(l, n, id, 20, 1, matches, &found);
        if (window.get(s + 1) == ' ') {
            addSuffixMatch(l, n, id, 31, 2, matches, &found);
            if (window.get(s + 2) == 'T' and window.get(s + 3) == 'h') {
                if (window.get(s + 4) == 'e') {
                    if (window.get(s + 5) == ' ') {
                        addSuffixMatch(l, n, id, 43, 6, matches, &found);
                    }
                } else if (window.get(s + 4) == 'i') {
                    if (window.get(s + 5) == 's' and window.get(s + 6) == ' ') {
                        addSuffixMatch(l, n, id, 75, 7, matches, &found);
                    }
                }
            }
        }
    } else if (c0 == ',') {
        addSuffixMatch(l, n, id, 76, 1, matches, &found);
        if (window.get(s + 1) == ' ') {
            addSuffixMatch(l, n, id, 14, 2, matches, &found);
        }
    } else if (c0 == '\n') {
        addSuffixMatch(l, n, id, 22, 1, matches, &found);
        if (window.get(s + 1) == '\t') {
            addSuffixMatch(l, n, id, 50, 2, matches, &found);
        }
    } else if (c0 == ']') {
        addSuffixMatch(l, n, id, 24, 1, matches, &found);
    } else if (c0 == '\'') {
        addSuffixMatch(l, n, id, 36, 1, matches, &found);
    } else if (c0 == ':') {
        addSuffixMatch(l, n, id, 51, 1, matches, &found);
    } else if (c0 == '(') {
        addSuffixMatch(l, n, id, 57, 1, matches, &found);
    } else if (c0 == '=') {
        if (window.get(s + 1) == '"') {
            addSuffixMatch(l, n, id, 70, 2, matches, &found);
        } else if (window.get(s + 1) == '\'') {
            addSuffixMatch(l, n, id, 86, 2, matches, &found);
        }
    } else if (c0 == 'a') {
        if (window.get(s + 1) == 'l' and window.get(s + 2) == ' ') {
            addSuffixMatch(l, n, id, 84, 3, matches, &found);
        }
    } else if (c0 == 'e') {
        if (window.get(s + 1) == 'd') {
            if (window.get(s + 2) == ' ') addSuffixMatch(l, n, id, 53, 3, matches, &found);
        } else if (window.get(s + 1) == 'r') {
            if (window.get(s + 2) == ' ') addSuffixMatch(l, n, id, 82, 3, matches, &found);
        } else if (window.get(s + 1) == 's') {
            if (window.get(s + 2) == 't' and window.get(s + 3) == ' ') {
                addSuffixMatch(l, n, id, 95, 4, matches, &found);
            }
        }
    } else if (c0 == 'f') {
        if (window.get(s + 1) == 'u' and window.get(s + 2) == 'l' and
            window.get(s + 3) == ' ')
        {
            addSuffixMatch(l, n, id, 90, 4, matches, &found);
        }
    } else if (c0 == 'i') {
        if (window.get(s + 1) == 'v') {
            if (window.get(s + 2) == 'e' and window.get(s + 3) == ' ') {
                addSuffixMatch(l, n, id, 92, 4, matches, &found);
            }
        } else if (window.get(s + 1) == 'z') {
            if (window.get(s + 2) == 'e' and window.get(s + 3) == ' ') {
                addSuffixMatch(l, n, id, 100, 4, matches, &found);
            }
        }
    } else if (c0 == 'l') {
        if (window.get(s + 1) == 'e') {
            if (window.get(s + 2) == 's' and window.get(s + 3) == 's' and
                window.get(s + 4) == ' ')
            {
                addSuffixMatch(l, n, id, 93, 5, matches, &found);
            }
        } else if (window.get(s + 1) == 'y') {
            if (window.get(s + 2) == ' ') addSuffixMatch(l, n, id, 61, 3, matches, &found);
        }
    } else if (c0 == 'o') {
        if (window.get(s + 1) == 'u' and window.get(s + 2) == 's' and
            window.get(s + 3) == ' ')
        {
            addSuffixMatch(l, n, id, 106, 4, matches, &found);
        }
    }
    return found;
}

/// Apply the transform branches for UPPERCASE_FIRST / UPPERCASE_ALL entries.
fn matchUppercaseWord(
    window: hasher.Window,
    base: usize,
    l: usize,
    n: usize,
    id: usize,
    transform: u8,
    max_length: usize,
    matches: *[max_match_len + 1]u32,
) bool {
    const is_all_caps = transform != 10;
    if (!isMatch(window, base, l, transform, id, max_length)) return false;
    const found = true;
    addMatch(id + (if (is_all_caps) @as(usize, 44) else 9) * n, l, l, matches);
    if (l + 1 >= max_length) return found;
    const s = base + l;
    const c0 = window.get(s);
    if (c0 == ' ') {
        addMatch(id + (if (is_all_caps) @as(usize, 68) else 4) * n, l + 1, l, matches);
    } else if (c0 == '"') {
        addMatch(id + (if (is_all_caps) @as(usize, 87) else 66) * n, l + 1, l, matches);
        if (window.get(s + 1) == '>') {
            addMatch(id + (if (is_all_caps) @as(usize, 97) else 69) * n, l + 2, l, matches);
        }
    } else if (c0 == '.') {
        addMatch(id + (if (is_all_caps) @as(usize, 101) else 79) * n, l + 1, l, matches);
        if (window.get(s + 1) == ' ') {
            addMatch(id + (if (is_all_caps) @as(usize, 114) else 88) * n, l + 2, l, matches);
        }
    } else if (c0 == ',') {
        addMatch(id + (if (is_all_caps) @as(usize, 112) else 99) * n, l + 1, l, matches);
        if (window.get(s + 1) == ' ') {
            addMatch(id + (if (is_all_caps) @as(usize, 107) else 58) * n, l + 2, l, matches);
        }
    } else if (c0 == '\'') {
        addMatch(id + (if (is_all_caps) @as(usize, 94) else 74) * n, l + 1, l, matches);
    } else if (c0 == '(') {
        addMatch(id + (if (is_all_caps) @as(usize, 113) else 78) * n, l + 1, l, matches);
    } else if (c0 == '=') {
        if (window.get(s + 1) == '"') {
            addMatch(id + (if (is_all_caps) @as(usize, 105) else 104) * n, l + 2, l, matches);
        } else if (window.get(s + 1) == '\'') {
            addMatch(id + (if (is_all_caps) @as(usize, 116) else 108) * n, l + 2, l, matches);
        }
    }
    return found;
}

/// The reference's `BrotliFindAllStaticDictionaryMatchesFor`: find every
/// dictionary match at `base` (the current input position, absolute stream
/// index) with produced length in `[min_length, max_length]`, keeping the
/// smallest packed `(distance << 5) + len_code` per length in `matches`.
/// `matches` must start filled with `invalid_match`.
pub fn findAllStaticDictionaryMatches(
    window: hasher.Window,
    base: usize,
    min_length: usize,
    max_length: usize,
    matches: *[max_match_len + 1]u32,
) bool {
    var has_found_match = false;

    // The identity bucket: Hash15(data).
    var offset: usize = bucketOffset(hash15At(window, base));
    var end = offset == 0;
    while (!end) {
        const w = wordAt(offset);
        offset += 1;
        const l: usize = w.len & 0x1F;
        const n: usize = @as(usize, 1) << data.ndbits[l];
        const id: usize = w.idx;
        end = (w.len & 0x80) != 0;
        if (w.transform == 0) {
            if (matchIdentityWord(window, base, l, n, id, min_length, max_length, matches)) {
                has_found_match = true;
            }
        } else {
            if (matchUppercaseWord(window, base, l, n, id, w.transform, max_length, matches)) {
                has_found_match = true;
            }
        }
    }

    // Transforms with prefixes " " and ".".
    if (max_length >= 5 and (window.get(base) == ' ' or window.get(base) == '.')) {
        const is_space = window.get(base) == ' ';
        var o: usize = bucketOffset(hash15At(window, base + 1));
        var done = o == 0;
        while (!done) {
            const w = wordAt(o);
            o += 1;
            const l: usize = w.len & 0x1F;
            const n: usize = @as(usize, 1) << data.ndbits[l];
            const id: usize = w.idx;
            done = (w.len & 0x80) != 0;
            if (w.transform == 0) {
                if (!isMatch(window, base + 1, l, 0, id, max_length - 1)) continue;
                addMatch(id + (if (is_space) @as(usize, 6) else 32) * n, l + 1, l, matches);
                has_found_match = true;
                if (l + 2 >= max_length) continue;
                const s = base + l + 1;
                const c0 = window.get(s);
                if (c0 == ' ') {
                    addMatch(id + (if (is_space) @as(usize, 2) else 77) * n, l + 2, l, matches);
                } else if (c0 == '(') {
                    addMatch(id + (if (is_space) @as(usize, 89) else 67) * n, l + 2, l, matches);
                } else if (is_space) {
                    if (c0 == ',') {
                        addMatch(id + 103 * n, l + 2, l, matches);
                        if (window.get(s + 1) == ' ') {
                            addMatch(id + 33 * n, l + 3, l, matches);
                        }
                    } else if (c0 == '.') {
                        addMatch(id + 71 * n, l + 2, l, matches);
                        if (window.get(s + 1) == ' ') {
                            addMatch(id + 52 * n, l + 3, l, matches);
                        }
                    } else if (c0 == '=') {
                        if (window.get(s + 1) == '"') {
                            addMatch(id + 81 * n, l + 3, l, matches);
                        } else if (window.get(s + 1) == '\'') {
                            addMatch(id + 98 * n, l + 3, l, matches);
                        }
                    }
                }
            } else if (is_space) {
                const is_all_caps = w.transform != 10;
                if (!isMatch(window, base + 1, l, w.transform, id, max_length - 1)) continue;
                addMatch(id + (if (is_all_caps) @as(usize, 85) else 30) * n, l + 1, l, matches);
                has_found_match = true;
                if (l + 2 >= max_length) continue;
                const s = base + l + 1;
                const c0 = window.get(s);
                if (c0 == ' ') {
                    addMatch(
                        id + (if (is_all_caps) @as(usize, 83) else 15) * n,
                        l + 2,
                        l,
                        matches,
                    );
                } else if (c0 == ',') {
                    if (!is_all_caps) addMatch(id + 109 * n, l + 2, l, matches);
                    if (window.get(s + 1) == ' ') {
                        addMatch(
                            id + (if (is_all_caps) @as(usize, 111) else 65) * n,
                            l + 3,
                            l,
                            matches,
                        );
                    }
                } else if (c0 == '.') {
                    addMatch(
                        id + (if (is_all_caps) @as(usize, 115) else 96) * n,
                        l + 2,
                        l,
                        matches,
                    );
                    if (window.get(s + 1) == ' ') {
                        addMatch(
                            id + (if (is_all_caps) @as(usize, 117) else 91) * n,
                            l + 3,
                            l,
                            matches,
                        );
                    }
                } else if (c0 == '=') {
                    if (window.get(s + 1) == '"') {
                        addMatch(
                            id + (if (is_all_caps) @as(usize, 110) else 118) * n,
                            l + 3,
                            l,
                            matches,
                        );
                    } else if (window.get(s + 1) == '\'') {
                        addMatch(
                            id + (if (is_all_caps) @as(usize, 119) else 120) * n,
                            l + 3,
                            l,
                            matches,
                        );
                    }
                }
            }
        }
    }

    if (max_length >= 6) {
        // Transforms with prefixes "e ", "s ", ", " and "\xC2\xA0".
        const b0 = window.get(base);
        const b1 = window.get(base + 1);
        if ((b1 == ' ' and (b0 == 'e' or b0 == 's' or b0 == ',')) or
            (b0 == 0xC2 and b1 == 0xA0))
        {
            var o: usize = bucketOffset(hash15At(window, base + 2));
            var done = o == 0;
            while (!done) {
                const w = wordAt(o);
                o += 1;
                const l: usize = w.len & 0x1F;
                const n: usize = @as(usize, 1) << data.ndbits[l];
                const id: usize = w.idx;
                done = (w.len & 0x80) != 0;
                if (w.transform == 0 and isMatch(window, base + 2, l, 0, id, max_length - 2)) {
                    if (b0 == 0xC2) {
                        addMatch(id + 102 * n, l + 2, l, matches);
                        has_found_match = true;
                    } else if (l + 2 < max_length and window.get(base + l + 2) == ' ') {
                        const t: usize = if (b0 == 'e') 18 else if (b0 == 's') 7 else 13;
                        addMatch(id + t * n, l + 3, l, matches);
                        has_found_match = true;
                    }
                }
            }
        }
    }

    if (max_length >= 9) {
        // Transforms with prefixes " the " and ".com/".
        const b0 = window.get(base);
        const b1 = window.get(base + 1);
        const b2 = window.get(base + 2);
        const b3 = window.get(base + 3);
        const b4 = window.get(base + 4);
        const is_the = b0 == ' ' and b1 == 't' and b2 == 'h' and b3 == 'e' and b4 == ' ';
        const is_com = b0 == '.' and b1 == 'c' and b2 == 'o' and b3 == 'm' and b4 == '/';
        if (is_the or is_com) {
            var o: usize = bucketOffset(hash15At(window, base + 5));
            var done = o == 0;
            while (!done) {
                const w = wordAt(o);
                o += 1;
                const l: usize = w.len & 0x1F;
                const n: usize = @as(usize, 1) << data.ndbits[l];
                const id: usize = w.idx;
                done = (w.len & 0x80) != 0;
                if (w.transform == 0 and isMatch(window, base + 5, l, 0, id, max_length - 5)) {
                    addMatch(id + (if (b0 == ' ') @as(usize, 41) else 72) * n, l + 5, l, matches);
                    has_found_match = true;
                    if (l + 5 < max_length) {
                        const s = base + l + 5;
                        if (b0 == ' ') {
                            if (l + 8 < max_length and
                                window.get(s) == ' ' and
                                window.get(s + 1) == 'o' and
                                window.get(s + 2) == 'f' and
                                window.get(s + 3) == ' ')
                            {
                                addMatch(id + 62 * n, l + 9, l, matches);
                                if (l + 12 < max_length and
                                    window.get(s + 4) == 't' and
                                    window.get(s + 5) == 'h' and
                                    window.get(s + 6) == 'e' and
                                    window.get(s + 7) == ' ')
                                {
                                    addMatch(id + 73 * n, l + 13, l, matches);
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    return has_found_match;
}

test "the generated full dictionary LUT matches the reference CRC-32" {
    // Google brotli v1.2.1 c/enc/static_dict_lut_inc.h, packed by
    // scripts/brotli_encoder_static_lut_gen.py.
    const crc = std.hash.crc.@"CRC-32/ISO-HDLC".hash(blob);
    try testing.expectEqual(generated.table_crc32, crc);
    try testing.expectEqual(@as(usize, 32768 * 2 + 31705 * 4), blob.len);
}
