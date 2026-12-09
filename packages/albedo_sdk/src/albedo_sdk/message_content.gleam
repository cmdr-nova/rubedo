//// Provider replay content inspection shared by durable projections and workers.

import albedo_model as types
import albedo_model/reasoning
import albedo_model/replay
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Decoded assistant output parts from a provider replay item.
pub type ReplayParts {
  ReplayParts(
    text: String,
    refusal: Option(String),
    calls: List(types.ToolCall),
    /// Answer text and refusal text in the order the message carried them,
    /// for a projection that keeps what was said in sequence. A Chat
    /// Completions message carries its refusal apart, after its text.
    spoken: String,
  )
}

type ResponsePart {
  TextPart(String)
  RefusalPart(String)
  EmptyPart
}

/// Text rendered as an assistant message in the transcript.
pub fn visible_assistant_text(input: types.Input) -> Option(String) {
  let text = case input {
    types.Assistant(value) -> value
    types.Replay(item) -> output_text(item)
    _ -> ""
  }
  case text {
    "" -> None
    value -> Some(value)
  }
}

/// A completed assistant row's phase; a Responses message's own label wins.
pub fn assistant_phase(
  input: types.Input,
  fallback: Option(String),
) -> Option(String) {
  case fallback, visible_assistant_text(input) {
    None, _ | _, None -> None
    Some(_), Some(_) ->
      case input {
        types.Replay(item) ->
          case types.replay_protocol(item), optional_text(item, "phase") {
            types.Responses, Some("commentary") -> Some("commentary")
            types.Responses, Some("final_answer") -> Some("final")
            _, _ -> fallback
          }
        _ -> fallback
      }
  }
}

/// The fields for `key` when `value` is present: absent optional fields are
/// omitted from objects, not sent null.
pub fn opt(
  key: String,
  value: Option(a),
  encode: fn(a) -> json.Json,
) -> List(#(String, json.Json)) {
  case value {
    Some(val) -> [#(key, encode(val))]
    None -> []
  }
}

/// Decode assistant text, optional refusal, and tool calls from a Chat
/// Completions or Responses replay item, all or nothing: cross-provider
/// projection rebuilds the item from them, so a malformed one fails it. It
/// reads only those fields, so provider details it does not need, such as a
/// `reasoning_details` of any shape, never fail the item. `calls` and
/// `output_text` read their own fields with the same field decoders, so a
/// malformed sibling (a numeric `refusal`, say) hides neither.
pub fn replay_parts(item: types.ReplayItem) -> Result(ReplayParts, Nil) {
  let decoder = case types.replay_protocol(item) {
    types.ChatCompletions -> chat_parts_decoder()
    types.Responses -> responses_parts_decoder()
  }
  types.inspect_item(item, decoder) |> result.replace_error(Nil)
}

/// Assistant text and tool calls from a replay item as snapcompact's
/// archive has always read them; `Error(Nil)` when the item is not that
/// shape, and the archive then keeps the item's raw JSON. Stricter than
/// `replay_parts`: a null `tool_calls`, a null Responses message `content`,
/// or a non-string part `text` fails, and a refusal reads as no text. The
/// archive's saved text must stay byte-identical for rows already archived,
/// so leave this reading as it is.
pub fn assistant_parts(
  item: types.ReplayItem,
) -> Result(#(String, List(types.ToolCall)), Nil) {
  let decoder = case types.replay_protocol(item) {
    types.ChatCompletions -> {
      use text <- decode.optional_field(
        "content",
        "",
        decode.optional(decode.string) |> decode.map(option.unwrap(_, "")),
      )
      use calls <- decode.optional_field(
        "tool_calls",
        [],
        decode.list(replay.tool_call_decoder()),
      )
      decode.success(#(text, calls))
    }
    types.Responses -> {
      use kind <- decode.field("type", decode.string)
      case kind {
        "message" -> {
          use parts <- decode.optional_field(
            "content",
            [],
            decode.list(decode.optional_field(
              "text",
              "",
              decode.string,
              decode.success,
            )),
          )
          decode.success(#(string.concat(parts), []))
        }
        "function_call" -> {
          use id <- decode.field("call_id", decode.string)
          use name <- decode.field("name", decode.string)
          use arguments <- decode.field("arguments", decode.string)
          decode.success(#("", [types.ToolCall(id, name, arguments)]))
        }
        _ -> decode.success(#("", []))
      }
    }
  }
  types.inspect_item(item, decoder) |> result.replace_error(Nil)
}

/// Read visible answer text from a Chat Completions or Responses replay item.
/// Return an empty string for absent or undecodable text. Only the text
/// fields are read, so a malformed call or refusal beside them hides nothing.
pub fn output_text(item: types.ReplayItem) -> String {
  let decoder = case types.replay_protocol(item) {
    types.ChatCompletions -> chat_text()
    types.Responses ->
      responses_kind(fn(kind) {
        case kind {
          "message" -> responses_message() |> decode.map(message_text)
          _ -> decode.success("")
        }
      })
  }
  types.inspect_item(item, decoder) |> result.unwrap("")
}

/// Reasoning text saved with a provider item, rendered apart from the answer.
pub fn thinking_text(item: types.ReplayItem) -> String {
  case types.replay_protocol(item) {
    types.ChatCompletions ->
      types.inspect_item(item, reasoning.text_decoder()) |> result.unwrap("")
    types.Responses ->
      case item_kind(item) {
        "reasoning" ->
          case responses_fragments(item, "summary") {
            [] -> responses_fragments(item, "content")
            summary -> summary
          }
          |> string.join("\n\n")
        _ -> ""
      }
  }
}

/// Reasoning text for summaries: keeps distinct Chat Completions alias text
/// without repeating duplicates, and Responses reasoning summary and content.
pub fn summary_thinking_text(item: types.ReplayItem) -> String {
  case types.replay_protocol(item) {
    types.ChatCompletions ->
      types.inspect_item(item, reasoning.summary_text_decoder())
      |> result.unwrap("")
    types.Responses ->
      case item_kind(item) {
        "reasoning" ->
          list.append(
            responses_fragments(item, "summary"),
            responses_fragments(item, "content"),
          )
          |> list.unique
          |> string.join("\n")
        _ -> ""
      }
  }
}

/// Extract function calls from a replay input. Other inputs and undecodable
/// call data contribute no calls. Only the call fields are read, so a
/// malformed answer text or refusal beside them hides no call.
pub fn calls(input: types.Input) -> List(types.ToolCall) {
  case input {
    types.Replay(item) -> replay_calls(item)
    _ -> []
  }
}

fn replay_calls(item: types.ReplayItem) -> List(types.ToolCall) {
  let decoder = case types.replay_protocol(item) {
    types.ChatCompletions -> chat_calls()
    types.Responses -> responses_calls_decoder()
  }
  types.inspect_item(item, decoder) |> result.unwrap([])
}

fn responses_calls_decoder() -> decode.Decoder(List(types.ToolCall)) {
  use kind <- responses_kind
  case kind {
    "function_call" -> responses_call() |> decode.map(list.wrap)
    _ -> decode.success([])
  }
}

// Field decoders, shared by the whole reading and the independent ones.

fn chat_text() -> decode.Decoder(String) {
  decode.optional_field(
    "content",
    None,
    decode.optional(decode.string),
    fn(text) { decode.success(option.unwrap(text, "")) },
  )
}

fn chat_calls() -> decode.Decoder(List(types.ToolCall)) {
  decode.optional_field(
    "tool_calls",
    None,
    decode.optional(decode.list(replay.tool_call_decoder())),
    fn(calls) { decode.success(option.unwrap(calls, [])) },
  )
}

fn chat_refusal() -> decode.Decoder(Option(String)) {
  decode.optional_field(
    "refusal",
    None,
    decode.optional(decode.string),
    decode.success,
  )
}

fn responses_kind(next: fn(String) -> decode.Decoder(a)) -> decode.Decoder(a) {
  decode.field("type", decode.string, next)
}

/// A Responses message's content parts; a malformed part reads as empty.
fn responses_message() -> decode.Decoder(List(ResponsePart)) {
  decode.optional_field(
    "content",
    [],
    decode.optional(decode.list(response_part_decoder()))
      |> decode.map(option.unwrap(_, [])),
    decode.success,
  )
}

fn responses_call() -> decode.Decoder(types.ToolCall) {
  use id <- decode.field("call_id", decode.string)
  use name <- decode.field("name", decode.string)
  use arguments <- decode.field("arguments", decode.string)
  decode.success(types.ToolCall(id, name, arguments))
}

fn message_text(parts: List(ResponsePart)) -> String {
  list.filter_map(parts, fn(part) {
    case part {
      TextPart(value) -> Ok(value)
      _ -> Error(Nil)
    }
  })
  |> string.concat
}

fn chat_parts_decoder() -> decode.Decoder(ReplayParts) {
  use text <- decode.then(chat_text())
  use calls <- decode.then(chat_calls())
  use refusal <- decode.then(chat_refusal())
  decode.success(ReplayParts(
    text,
    refusal,
    calls,
    text <> option.unwrap(refusal, ""),
  ))
}

fn responses_parts_decoder() -> decode.Decoder(ReplayParts) {
  use kind <- responses_kind
  case kind {
    "message" -> {
      use parts <- decode.then(responses_message())
      let refusals =
        list.filter_map(parts, fn(part) {
          case part {
            RefusalPart(value) -> Ok(value)
            _ -> Error(Nil)
          }
        })
      let refusal = case refusals {
        [] -> None
        _ -> Some(string.concat(refusals))
      }
      let spoken =
        list.map(parts, fn(part) {
          case part {
            TextPart(value) | RefusalPart(value) -> value
            EmptyPart -> ""
          }
        })
        |> string.concat
      decode.success(ReplayParts(message_text(parts), refusal, [], spoken))
    }
    "function_call" -> {
      use call <- decode.then(responses_call())
      decode.success(ReplayParts("", None, [call], ""))
    }
    _ -> decode.success(ReplayParts("", None, [], ""))
  }
}

fn response_part_decoder() -> decode.Decoder(ResponsePart) {
  let text_part =
    decode.field("text", decode.string, fn(t) { decode.success(TextPart(t)) })
  let refusal_part =
    decode.field("refusal", decode.string, fn(r) {
      decode.success(RefusalPart(r))
    })
  use kind <- decode.optional_field("type", "", decode.string)
  case kind {
    "refusal" -> decode.one_of(refusal_part, [decode.success(EmptyPart)])
    _ -> decode.one_of(text_part, [refusal_part, decode.success(EmptyPart)])
  }
}

fn optional_text(item: types.ReplayItem, name: String) -> Option(String) {
  types.inspect_item(
    item,
    decode.field(name, decode.optional(decode.string), decode.success),
  )
  |> result.unwrap(None)
}

fn item_kind(item: types.ReplayItem) -> String {
  types.inspect_item(item, decode.field("type", decode.string, decode.success))
  |> result.unwrap("")
}

fn responses_fragments(item: types.ReplayItem, name: String) -> List(String) {
  let part =
    decode.one_of(decode.field("text", decode.string, decode.success), [
      decode.success(""),
    ])
  let fragments =
    decode.optional(decode.list(part))
    |> decode.map(option.unwrap(_, []))
  types.inspect_item(
    item,
    decode.optional_field(name, [], fragments, decode.success),
  )
  |> result.unwrap([])
  |> list.filter(fn(text) { text != "" })
}
