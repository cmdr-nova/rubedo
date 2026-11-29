//// The Claude Code channel contract's messaging half: a server declares
//// `capabilities.experimental["claude/channel"]` when it opens, then pushes
//// `notifications/claude/channel` with `{content, meta?}` params per event
//// (code.claude.com/docs/en/channels-reference.md, "Notification format").
//// Only that direction is implemented: a channel's reply tools already reach
//// the model through `mcp.call`, and permission relay is out of scope.
////
//// A notification is untrusted server data, and a server may push one whether
//// or not it declared the capability, so this module bounds every part before
//// anything keeps it: a header of meta pairs whose keys are identifiers, at
//// most `meta_limit` of them and `value_limit` scalars a value, and a content
//// body of at most `content_limit` scalars. A notification with no content to
//// read is refused rather than delivered, which the listener logs and drops;
//// an unusable meta entry is dropped on its own, as the contract asks, since
//// the content beside it is still an event.

import albedo_bytes/scalars
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/result
import gleam/string

/// Scalars of content one event keeps; the rest is cut and marked, as
/// Discord's ingest cuts a message at the same length.
pub const content_limit = 16_384

/// Meta pairs one header keeps, in key order.
pub const meta_limit = 16

/// Scalars of one meta value one header keeps.
pub const value_limit = 256

/// Bytes of one meta key one header keeps: the contract asks only for
/// letters, digits and underscores, and a key longer than this names no
/// routing context a channel emits, so it is dropped rather than kept
/// unbounded.
pub const key_limit = 64

/// Why a notification delivered nothing.
pub type Refusal {
  /// Its params were not an object, or carried no `content`, or carried a
  /// content that is not a string or is empty.
  NoContent
}

pub fn refusal_text(refusal: Refusal) -> String {
  case refusal {
    NoContent -> "the notification carried no content to deliver"
  }
}

/// The body one `notifications/claude/channel` params value delivers: a
/// header line naming the server and its meta, then the content.
pub fn decode(server: String, params: Dynamic) -> Result(String, Refusal) {
  use content <- result.try(content(params))
  Ok(format(server, content, meta(params)))
}

/// The header line and content of one event, each part already bounded.
pub fn format(
  server: String,
  content: String,
  meta: List(#(String, String)),
) -> String {
  let attributes =
    string.concat(
      list.map(meta, fn(pair) {
        " " <> pair.0 <> "=\"" <> escape(pair.1) <> "\""
      }),
    )
  let header = "[mcp:" <> server <> attributes <> "]"
  header <> "\n" <> bounded_content(content)
}

/// A header value stays on one line and inside its quotes. A backslash and a
/// double quote are escaped as the contract's values ask; a newline and a
/// carriage return, which would end the header line on their own, are written
/// as `\n` and `\r`.
pub fn escape(value: String) -> String {
  value
  |> string.replace("\\", "\\\\")
  |> string.replace("\"", "\\\"")
  |> string.replace("\n", "\\n")
  |> string.replace("\r", "\\r")
}

fn content(params: Dynamic) -> Result(String, Refusal) {
  case
    decode.run(params, decode.field("content", decode.string, decode.success))
  {
    Ok(text) if text != "" -> Ok(text)
    _ -> Error(NoContent)
  }
}

fn bounded_content(content: String) -> String {
  case scalars.length(content) > content_limit {
    True -> scalars.take(content, content_limit) <> "\n[truncated]"
    False -> content
  }
}

/// The usable meta pairs, in key order, bounded per value. A `meta` that is
/// not an object contributes none.
fn meta(params: Dynamic) -> List(#(String, String)) {
  case decode.run(params, decode.at(["meta"], decode.dynamic)) {
    Ok(value) ->
      case decode.run(value, decode.dict(decode.string, decode.dynamic)) {
        Ok(fields) -> pairs(dict.to_list(fields))
        Error(_) -> []
      }
    Error(_) -> []
  }
}

fn pairs(fields: List(#(String, Dynamic))) -> List(#(String, String)) {
  fields
  |> list.filter_map(fn(field) {
    case decode.run(field.1, decode.string), identifier(field.0) {
      Ok(text), True -> Ok(#(field.0, text))
      _, _ -> Error(Nil)
    }
  })
  |> dict.from_list
  |> dict.to_list
  |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
  |> list.take(meta_limit)
  |> list.map(fn(pair) { #(pair.0, bounded_value(pair.1)) })
}

fn bounded_value(value: String) -> String {
  case scalars.length(value) > value_limit {
    True -> scalars.take(value, value_limit)
    False -> value
  }
}

/// Whether `name` is an identifier the contract accepts as a meta key:
/// letters, digits and underscores only, and bounded.
fn identifier(name: String) -> Bool {
  name != ""
  && string.byte_size(name) <= key_limit
  && all_bytes(bit_array.from_string(name), identifier_byte)
}

fn identifier_byte(byte: Int) -> Bool {
  { byte >= 0x41 && byte <= 0x5A }
  || { byte >= 0x61 && byte <= 0x7A }
  || { byte >= 0x30 && byte <= 0x39 }
  || byte == 0x5F
}

fn all_bytes(bytes: BitArray, valid: fn(Int) -> Bool) -> Bool {
  case bytes {
    <<byte, rest:bytes>> -> valid(byte) && all_bytes(rest, valid)
    _ -> True
  }
}
