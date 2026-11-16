//// Images as albedo's provider requests carry them: transport data checked
//// by `albedo_image` against albedo's size limit, as a `types.Image`.

import albedo/openai_api/types
import albedo_image
import gleam/result
import gleam/string

/// Decode canonical base64 and derive MIME and dimensions from bounded headers.
/// This verifies transport metadata and that the stream reaches its end, not
/// that the compressed image inside decodes.
pub fn validate(
  mime_type: String,
  data: String,
  width: Int,
  height: Int,
  bytes: Int,
) -> Result(types.Image, String) {
  use image <- result.try(
    types.image(mime_type, data, width, height, bytes)
    |> result.map_error(string.inspect),
  )
  use inspected <- result.try(
    albedo_image.inspect(data, types.max_image_bytes)
    |> result.replace_error("invalid image payload or header"),
  )
  case inspected == albedo_image.Image(mime_type, width, height, bytes) {
    True -> Ok(image)
    False -> Error("image metadata does not match its payload")
  }
}

/// An image whose MIME type and dimensions are read from its own header.
pub fn from_base64(data: String) -> Result(types.Image, String) {
  use albedo_image.Image(mime_type, width, height, bytes) <- result.try(
    albedo_image.inspect(data, types.max_image_bytes)
    |> result.replace_error("not a PNG, JPEG, or WebP albedo can read"),
  )
  types.image(mime_type, data, width, height, bytes)
  |> result.map_error(fn(error) {
    case error {
      types.InvalidRequest(message) -> message
      other -> string.inspect(other)
    }
  })
}
