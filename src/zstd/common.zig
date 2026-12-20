//! Little-endian integer access for the zstd codec. RFC 8878 stores its
//! multi-byte fields least-significant byte first: the Magic_Number
//! (`§3.1.1`), the Block_Header (`§3.1.1.2`), Frame_Content_Size
//! (`§3.1.1.1.4`), the literals Jump_Table sizes (`§3.1.1.3.1.6`), and the
//! checksum trailer (`§3.1.1`). `readInt` is `internal.int`'s little-endian
//! reader, so call sites pass no endianness.

const internal = @import("../internal/root.zig");

/// The C's `ZSTD_strategy` values the landed finders implement: the finder,
/// splitter, and sequences heuristic select their behavior by strategy, not
/// by level (level 2 crosses over between
/// the two by size class, and a dictionary's CDict parameters carry the
/// strategy too).
pub const Strategy = enum(u8) {
    fast = 1,
    dfast = 2,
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
