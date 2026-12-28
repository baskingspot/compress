//! Code shared by compress codecs. Not public API: neither the barrel
//! (`src/root.zig`) nor any codec namespace re-exports it, and there is no
//! build module for it. A codec imports it by relative path
//! (`@import("../internal/root.zig")`) and takes this directory along when it
//! is copied out of the repo.
//!
//! The layer imports only `std` and `fastmem` and holds no codec-specific
//! state.

/// Fixed-capacity buffer backed by an array (`ArrayBuffer`): the
/// `buffer + len` pair with assert-checked appends and resizes.
pub const array_buffer = @import("array_buffer.zig");
/// Copies from a comptime constant into a runtime buffer: the fastmem
/// restriction, explained in `constant.zig`.
pub const constant = @import("constant.zig");
/// The driver shared by container codecs over an inner codec (`ReaderHooks`,
/// `WriterHooks`, `EncodeHooks`, `DecodeHooks`, `readExact`). Each container
/// supplies its own framing type.
pub const container = @import("container.zig");
/// The CRC-32 kernel (ISO 3309, reflected 0xEDB88320; aarch64 CRC32
/// instructions, x86 PCLMULQDQ, or slice-by-16 tables; `foldCopyRaw` fuses
/// copy and fold) shared by the gzip and xz containers.
pub const crc32 = @import("crc32.zig");
/// Integer access with a fixed byte order (`Int`, `little`, `big`): the
/// `readInt` and `writeInt` that each codec's `common.zig` binds.
pub const int = @import("int.zig");
/// LZ77 match copies, including overlapping matches (`copyMatch`).
pub const match = @import("match.zig");
/// The reader lifecycle (`State`, `guard`, `fail`) and the generated
/// `Io.Reader` vtable entries (`VTable`).
pub const reader = @import("reader.zig");
/// Decode-overrun test helper: `fill` a target with a cycling byte pattern,
/// decode into it, then `expect` that the bytes past the decoded length are
/// untouched.
pub const sentinel = @import("sentinel.zig");
/// The generated `Io.Writer` vtable entries and the poisoned `finish` for
/// block-based compressing writers (`VTable`).
pub const writer = @import("writer.zig");
