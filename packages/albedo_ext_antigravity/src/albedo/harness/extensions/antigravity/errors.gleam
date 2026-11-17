//// Structured Cloud Code Assist account errors, before display truncation.

import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/result
import gleam/string

/// Google's suspension of an account for a Terms of Service violation.
pub type Suspension {
  Suspension(message: String, appeal: String)
}

/// An empty URL means verification is required but no usable link was supplied.
/// Other errors and malformed envelopes remain ordinary provider failures.
pub fn verification_url(body: String) -> Result(String, Nil) {
  use details <- result.try(
    json.parse(
      body,
      decode.at(["error", "details"], decode.list(decode.dynamic)),
    )
    |> result.replace_error(Nil),
  )
  let urls =
    list.filter_map(details, fn(detail) {
      case decode.run(detail, decode.at(["reason"], decode.string)) {
        Ok("VALIDATION_REQUIRED") ->
          Ok(
            decode.run(
              detail,
              decode.at(["metadata", "validation_url"], decode.string),
            )
            |> result.unwrap(""),
          )
        _ -> Error(Nil)
      }
    })
  case urls {
    [] -> Error(Nil)
    _ -> Ok(list.find(urls, fn(url) { url != "" }) |> result.unwrap(""))
  }
}

/// The suspension a 403 body reports: Google's message and its https appeal
/// link, each empty when the body has none. Error unless a detail's reason is
/// `TOS_VIOLATION`.
pub fn suspension(body: String) -> Result(Suspension, Nil) {
  use details <- result.try(
    json.parse(
      body,
      decode.at(["error", "details"], decode.list(decode.dynamic)),
    )
    |> result.replace_error(Nil),
  )
  use detail <- result.map(
    list.find(details, fn(detail) {
      decode.run(detail, decode.at(["reason"], decode.string))
      == Ok("TOS_VIOLATION")
    }),
  )
  let message =
    json.parse(body, decode.at(["error", "message"], decode.string))
    |> result.unwrap("")
  let appeal =
    decode.run(detail, decode.at(["metadata", "appeal_url"], decode.string))
    |> result.unwrap("")
  Suspension(string.trim(message), case string.starts_with(appeal, "https://") {
    True -> appeal
    False -> ""
  })
}
