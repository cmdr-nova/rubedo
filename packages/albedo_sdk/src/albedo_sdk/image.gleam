//// Images as albedo's provider requests carry them: transport data checked
//// by `albedo_image` against albedo's size limit, as a `types.Image`. Where
//// audio and video may go too, `media_from_base64` reads clips as well.

import albedo_image
import albedo_model as types
import albedo_model/refusal
import gleam/result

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
    |> result.map_error(refusal.describe),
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
  albedo_image.inspect(data, types.max_image_bytes)
  |> result.replace_error("not a PNG, JPEG, or WebP albedo can read")
  |> result.try(construct(data, _))
}

/// A picture as `from_base64` reads it, or a whole audio or video clip of a
/// type in `types.clip_types`, read from its container.
pub fn media_from_base64(data: String) -> Result(types.Image, String) {
  albedo_image.inspect_media(data, types.max_clip_bytes)
  |> result.replace_error(
    "not a PNG, JPEG or WebP image, or a whole WAV, MP3, AAC, FLAC, Ogg, MP4 or WebM clip albedo can read",
  )
  |> result.try(construct(data, _))
}

/// The MIME type, width and height of the whole PNG, JPEG or WebP in
/// `bytes`, within albedo's image size limit.
pub fn picture_meta(bytes: BitArray) -> Result(#(String, Int, Int), Nil) {
  use inspected <- result.try(albedo_image.inspect_media_bytes(
    bytes,
    types.max_image_bytes,
  ))
  case inspected {
    albedo_image.Image(mime, width, height, _) if width > 0 && height > 0 ->
      Ok(#(mime, width, height))
    _ -> Error(Nil)
  }
}

fn construct(
  data: String,
  inspected: albedo_image.Image,
) -> Result(types.Image, String) {
  let albedo_image.Image(mime_type, width, height, bytes) = inspected
  types.image(mime_type, data, width, height, bytes)
  |> result.map_error(fn(error) {
    case error {
      types.InvalidRequest(message) -> message
      other -> refusal.describe(other)
    }
  })
}
