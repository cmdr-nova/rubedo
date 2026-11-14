//// Historical image row encoding shared by transcript and cell storage.
//// Packed values are foreign data. Loading validates them and retains lazy
//// payload readers; it does not fetch stored images.

import albedo/harness/sdk/digest
import albedo/harness/sdk/term_codec
import albedo/openai_api/types
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/result

/// Pack an image into the historical foreign row format without storing it.
/// Use `load_all` to validate packed values read back from storage.
@external(erlang, "albedo_image_codec", "pack_image")
pub fn pack(image: types.Image) -> Dynamic

/// Validate and decode every packed image, failing the whole list on malformed
/// data. Stored payloads retain lazy readers that call `read` with the blob key
/// when consumed; decoding does not read those payloads.
pub fn load_all(
  images: List(Dynamic),
  read: fn(String) -> Result(String, Nil),
) -> Result(List(types.Image), Nil) {
  list.try_map(images, load(_, read))
}

/// Historical compaction fingerprint, reading stored payloads when necessary.
pub fn legacy_fingerprint(value: a) -> Result(String, Nil) {
  legacy(value) |> result.map(term_hash)
}

@external(erlang, "albedo_image_codec", "load")
fn load(
  image: Dynamic,
  read: fn(String) -> Result(String, Nil),
) -> Result(types.Image, Nil)

/// The term with every stored payload read back inline, as rows held images
/// before payloads moved to the image table.
@external(erlang, "albedo_image_codec", "legacy")
fn legacy(value: a) -> Result(Dynamic, Nil)

/// The stable digest of a term: its deterministic external term format,
/// SHA-256, lowercase hex. Compaction fingerprints hash the same way.
pub fn term_hash(term: a) -> String {
  term_codec.encode_deterministic(term) |> digest.sha256 |> digest.hex
}

/// Append the historical unavailable-image notice to the supplied text.
pub fn elision_marker(text: String) -> String {
  text <> "\n[image elided and is no longer available]"
}
