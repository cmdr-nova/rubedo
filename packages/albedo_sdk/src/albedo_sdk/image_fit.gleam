//// How image fit rows apply to earlier history images. A fit row (see
//// `transcript.ImageFit`) stands in for every earlier occurrence of its source
//// image, so a history read through any row is what the model was sent then.
//// New fits are request-local copies rather than transcript rows.

import albedo_model as types
import albedo_sdk/transcript
import gleam/bit_array
import gleam/crypto
import gleam/dict.{type Dict}
import gleam/list
import gleam/result
import gleam/string

pub const origin = "image scaled"

/// Later fits composed while walking durable rows backwards.
pub opaque type Replacements {
  Replacements(Dict(String, types.Image))
}

pub fn replacements() -> Replacements {
  Replacements(dict.new())
}

/// Earlier fits override the same source; their copy first receives later fits.
pub fn add(
  replacements: Replacements,
  fit: transcript.ImageFit,
) -> Replacements {
  let Replacements(images) = replacements
  let image = dict.get(images, source(fit.image)) |> result.unwrap(fit.image)
  Replacements(dict.insert(images, fit.source, image))
}

pub fn apply_replacements(
  input: types.Input,
  replacements: Replacements,
) -> types.Input {
  let Replacements(images) = replacements
  let swap = fn(image) {
    dict.get(images, source(image)) |> result.unwrap(image)
  }
  case input {
    types.UserImage(text, images) ->
      types.UserImage(text, list.map(images, swap))
    types.ToolOutput(id, text, images) ->
      types.ToolOutput(id, text, list.map(images, swap))
    _ -> input
  }
}

/// The hash `sdk/image_codec` stores `image`'s payload under.
fn source(image: types.Image) -> String {
  case types.image_data(image) {
    types.StoredData(hash, _, _) -> hash
    types.InlineData(data) -> hash(data)
    types.HeldData(file) -> file
  }
}

fn hash(data: String) -> String {
  crypto.hash(crypto.Sha256, bit_array.from_string(data))
  |> bit_array.base16_encode
  |> string.lowercase
}
