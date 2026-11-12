//// Byte operations for binary protocol decoders. Protocol framing stays with
//// the caller; these operations only validate, checksum, or compact binaries.

/// CRC-32 of the complete bytes, used by framed protocols such as EventStream.
@external(erlang, "erlang", "crc32")
pub fn crc32(bytes: BitArray) -> Int

/// Copy a small sub-binary only when retaining it would pin a much larger
/// allocation. Already compact values are returned without copying.
@external(erlang, "albedo_sse_bytes", "compact")
pub fn compact(bytes: BitArray) -> BitArray

/// Validate UTF-8 with the runtime, returning the same bytes as a String.
@external(erlang, "albedo_sse_bytes", "utf8")
pub fn utf8(bytes: BitArray) -> Result(String, Nil)
