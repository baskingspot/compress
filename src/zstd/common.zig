//! Little-endian integer access for the zstd codec. RFC 8878 stores its
//! multi-byte fields least-significant byte first: the Magic_Number
//! (`§3.1.1`), the Block_Header (`§3.1.1.2`), Frame_Content_Size
//! (`§3.1.1.1.4`), the literals Jump_Table sizes (`§3.1.1.3.1.6`), and the
//! checksum trailer (`§3.1.1`). `readInt` is `internal.int`'s little-endian
//! reader, so call sites pass no endianness.

const internal = @import("../internal/root.zig");

/// The C's `ZSTD_strategy` values (`zstd.h`): the finder, splitter, and
/// sequences heuristic select their behavior by strategy, not by level
/// (every level crosses over between strategies by size class, and a
/// dictionary's CDict parameters carry the strategy too). Values 1-6 are
/// implemented; 7-9 are the optimal-parser strategies, named so the
/// strategy-dependent switches read like the C's.
pub const Strategy = enum(u8) {
    fast = 1,
    dfast = 2,
    greedy = 3,
    lazy = 4,
    lazy2 = 5,
    btlazy2 = 6,
    btopt = 7,
    btultra = 8,
    btultra2 = 9,

    /// `ZSTD_rowMatchFinderSupported` (`zstd_compress.c:225-227`): greedy
    /// through lazy2.
    pub fn rowSupported(strategy: Strategy) bool {
        return switch (strategy) {
            .greedy, .lazy, .lazy2 => true,
            else => false,
        };
    }
};

/// Reads an integer from memory with bit count specified by T.
/// The bit count of T must be evenly divisible by 8.
/// This function cannot fail and cannot cause undefined behavior.
/// Forces little-endianness.
pub const readInt = internal.int.little.readInt;
/// Writes an integer to memory, storing it in twos-complement.
/// This function always succeeds, has defined behavior for all inputs, but
/// the integer bit width must be divisible by 8.
/// Forces little-endianness.
pub const writeInt = internal.int.little.writeInt;
