//// A provider's own count of a request's input tokens, asked of its count
//// endpoint (OpenAI `/responses/input_tokens`, Anthropic
//// `/messages/count_tokens`, Gemini `:countTokens`). Each provider extension
//// encodes its request and names where the answer is; this module sends it
//// and reads the number. Nothing here estimates a count.

import albedo/harness/sdk/http
import albedo/harness/sdk/memo
import albedo/openai_api/types
import gleam/bit_array
import gleam/dynamic/decode
import gleam/json.{type Json}

/// Where a count is asked and how its answer reads.
pub type Endpoint {
  Endpoint(
    url: String,
    headers: List(#(String, String)),
    /// The path of the integer count in the provider's JSON answer.
    field: List(String),
    /// The provider's failure decoder, as its streaming exchange uses.
    refusal: fn(Int, String) -> types.Error,
  )
}

/// Routes that answered a count request with 404 or 405 are not asked again
/// for a day: an OpenAI-compatible gateway rarely serves the endpoint.
const absent = 86_400_000

fn missing() -> memo.Memo(Bool) {
  memo.new("token_count_absent", decode.bool)
}

/// The provider's count of `body`, the request as the endpoint takes it.
pub fn ask(endpoint: Endpoint, body: Json) -> Result(Int, types.Error) {
  case memo.get(missing(), endpoint.url) {
    Ok(True) -> Error(types.Unsupported("this route has no count endpoint"))
    _ -> {
      case
        http.post_json(
          endpoint.url,
          endpoint.headers,
          body,
          http.Timeouts(30_000, 10_000),
        )
      {
        Error(reason) -> Error(types.ConnectionError(reason))
        Ok(#(status, answer)) if status >= 200 && status < 300 ->
          case json.parse_bits(answer, decode.at(endpoint.field, decode.int)) {
            Ok(tokens) -> Ok(tokens)
            Error(_) ->
              Error(types.InvalidEvent("the count endpoint answered no count"))
          }
        Ok(#(status, answer)) -> {
          case status {
            404 | 405 -> memo.put_for(missing(), endpoint.url, True, absent)
            _ -> Nil
          }
          let body = case bit_array.to_string(answer) {
            Ok(text) -> text
            Error(Nil) -> ""
          }
          Error(endpoint.refusal(status, body))
        }
      }
    }
  }
}
