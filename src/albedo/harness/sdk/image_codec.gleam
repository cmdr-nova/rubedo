//// Historical image row encoding shared by transcript and cell storage.
//// Packed values are foreign data. Loading validates them and retains lazy
//// payload readers; it does not fetch stored images.

import albedo/openai_api/types
import gleam/dynamic.{type Dynamic}

/// Pack an image into the historical foreign row format without storing it.
/// Use `load_all` to validate packed values read back from storage.
@external(erlang, "albedo_image_codec", "pack_image")
pub fn pack(image: types.Image) -> Dynamic

/// Validate and decode every packed image, failing the whole list on malformed
/// data. Stored payloads retain lazy readers that call `read` with the blob key
/// when consumed; decoding does not read those payloads.
@external(erlang, "albedo_sdk_image", "load_all")
pub fn load_all(
  images: List(Dynamic),
  read: fn(String) -> Result(String, Nil),
) -> Result(List(types.Image), Nil)

/// Historical compaction fingerprint, reading stored payloads when necessary.
@external(erlang, "albedo_sdk_image", "legacy_fingerprint")
pub fn legacy_fingerprint(value: a) -> Result(String, Nil)

/// Append the historical unavailable-image notice to the supplied text.
pub fn elision_marker(text: String) -> String {
  text <> "\n[image elided and is no longer available]"
}
