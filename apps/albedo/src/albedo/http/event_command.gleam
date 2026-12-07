//// The commands a client sends on the event socket (`GET /events`), parsed
//// before any follow opens. docs/http-streams.md describes the protocol.

import albedo_sdk/http_api as sdk_http_api
import gleam/bit_array
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// The largest command the socket reads, in bytes.
pub const command_limit = 4096

pub type Target {
  SessionTarget(String)
  CollectionTarget
}

pub type Command {
  Ping
  Stop(String)
  Subscribe(String, Target, List(#(String, String)))
}

fn follow_key() -> decode.Decoder(String) {
  use key <- decode.then(decode.string)
  case key != "" && string.code_unit_size(key) <= 128 {
    True -> decode.success(key)
    False -> decode.failure(key, "event key of 1 to 128 bytes")
  }
}

fn parameter(name: String) -> decode.Decoder(Option(#(String, String))) {
  let value =
    decode.one_of(decode.string, [decode.map(decode.int, int.to_string)])
  decode.optional_field(
    name,
    None,
    decode.map(value, fn(value) { Some(#(name, value)) }),
    decode.success,
  )
}

/// The command `text` names, or the refusal to send back for it.
pub fn parse(text: String) -> Result(Command, sdk_http_api.Failure) {
  case string.code_unit_size(text) <= command_limit {
    True ->
      sdk_http_api.decode_json(
        bit_array.from_string(text),
        [
          "type",
          "key",
          "session_id",
          "scope",
          "tail",
          "after_generation",
          "after_seq",
        ],
        command(),
      )
    False -> Error(sdk_http_api.invalid("event command exceeds 4096 bytes"))
  }
}

fn command() -> decode.Decoder(Command) {
  use kind <- decode.field("type", decode.string)
  case kind {
    "ping" -> sdk_http_api.object(["type"], decode.success(Ping))
    "stop" ->
      sdk_http_api.object(
        ["type", "key"],
        decode.map(decode.field("key", follow_key(), decode.success), Stop),
      )
    "sessions" ->
      sdk_http_api.object(["type", "key", "scope"], {
        use key <- decode.field("key", follow_key())
        use scope <- decode.optional_field("scope", "roots", decode.string)
        decode.success(Subscribe(key, CollectionTarget, [#("scope", scope)]))
      })
    "session" ->
      sdk_http_api.object(
        ["type", "key", "session_id", "tail", "after_generation", "after_seq"],
        {
          use key <- decode.field("key", follow_key())
          use id <- decode.field("session_id", decode.string)
          use tail <- decode.then(parameter("tail"))
          use generation <- decode.then(parameter("after_generation"))
          use sequence <- decode.then(parameter("after_seq"))
          let parameters =
            list.filter_map([tail, generation, sequence], option.to_result(
              _,
              Nil,
            ))
          decode.success(Subscribe(key, SessionTarget(id), parameters))
        },
      )
    _ -> decode.failure(Ping, "known event command")
  }
}

/// The key to report a refused command under: its `key` when that is a
/// string of at most 128 bytes, otherwise empty, so a malformed command
/// cannot make an oversized error frame.
pub fn error_key(text: String) -> String {
  // A malformed command must not be able to make an oversized error frame.
  let text = case string.code_unit_size(text) <= command_limit {
    True -> text
    False -> ""
  }
  case json.parse(text, decode.field("key", decode.string, decode.success)) {
    Ok(key) ->
      case string.code_unit_size(key) <= 128 {
        True -> key
        False -> ""
      }
    Error(_) -> ""
  }
}
