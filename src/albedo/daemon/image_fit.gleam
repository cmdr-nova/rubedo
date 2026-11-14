//// History images fitted to a provider's edge by appending to the transcript.
////
//// New images over the limit are refused when attached, so what needs fitting
//// is history an earlier, looser provider accepted. Each such image is scaled
//// once, in albedo-render, and the copy is appended as an image fit row (see
//// transcript.ImageFit): loading the history swaps it in for every earlier
//// occurrence, so the transcript alone says what each request carried.
//// `albedo/harness/sdk/image_fit` applies fit rows when history is read.
////
//// TODO: a fit is permanent, so a switch back to a looser provider keeps the
//// copy. Fitting per edge would record the edge on the row and apply a fit
//// only while the provider needs it, which also needs the limit each request
//// ran under in the transcript.

import albedo/harness/sdk/image
import albedo/harness/sdk/image_fit
import albedo/harness/sdk/note
import albedo/harness/sdk/transcript
import albedo/openai_api/types
import gleam/int
import gleam/list
import gleam/option
import gleam/result

@external(erlang, "albedo_render", "fit")
fn render_fit(
  data: String,
  edge: Int,
) -> Result(#(String, String, Int, Int, Int), String)

/// A fit for every distinct image in `inputs` over `limits`, oldest first.
pub fn needed(
  limits: types.ImageLimits,
  inputs: List(types.Input),
) -> Result(List(transcript.ImageFit), String) {
  inputs
  |> list.flat_map(images)
  |> list.filter(fn(image) {
    option.is_some(types.image_refusal(limits, image))
  })
  |> list.try_fold([], fn(fits, original) {
    let source = image_fit.source(original)
    case list.any(fits, fn(fit: transcript.ImageFit) { fit.source == source }) {
      True -> Ok(fits)
      False -> {
        use data <- result.try(
          payload(original)
          |> result.replace_error(failed(
            limits.max_edge,
            "its payload is missing",
          )),
        )
        use image <- result.map(
          render_fit(data, limits.max_edge)
          |> result.try(fn(fitted) {
            let #(mime, data, width, height, bytes) = fitted
            image.validate(mime, data, width, height, bytes)
          })
          |> result.map_error(failed(limits.max_edge, _)),
        )
        [
          transcript.ImageFit(
            note(original, image, limits.max_edge),
            source,
            image,
          ),
          ..fits
        ]
      }
    }
  })
  |> result.map(list.reverse)
}

/// `input` with every image `fit` stands in for swapped for its copy.
pub fn apply(input: types.Input, fit: transcript.ImageFit) -> types.Input {
  let swap = fn(image) {
    case image_fit.source(image) == fit.source {
      True -> fit.image
      False -> image
    }
  }
  case input {
    types.UserImage(text, images) ->
      types.UserImage(text, list.map(images, swap))
    types.ToolOutput(id, text, images) ->
      types.ToolOutput(id, text, list.map(images, swap))
    _ -> input
  }
}

fn images(input: types.Input) -> List(types.Image) {
  case input {
    types.UserImage(_, images) | types.ToolOutput(_, _, images) -> images
    _ -> []
  }
}

fn payload(image: types.Image) -> Result(String, Nil) {
  case types.image_data(image) {
    types.InlineData(data) -> Ok(data)
    types.StoredData(_, _, read) -> read()
  }
}

fn failed(edge: Int, reason: String) -> String {
  "an image in this session is over this model's "
  <> int.to_string(edge)
  <> "px edge limit and could not be fitted: "
  <> reason
}

fn note(original: types.Image, fitted: types.Image, edge: Int) -> String {
  let size = fn(image) {
    let #(_, width, height, _) = types.image_meta(image)
    int.to_string(width) <> "x" <> int.to_string(height)
  }
  note.wrap(
    "image scaled",
    "An earlier image was scaled from "
      <> size(original)
      <> " to "
      <> size(fitted)
      <> " to fit this model's "
      <> int.to_string(edge)
      <> "px edge limit; the transcript keeps the original.",
  )
}
