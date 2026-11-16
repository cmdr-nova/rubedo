//// Shared ceremony for read-only retrieval tools: one place for the JSON
//// argument schema, the decode-and-usage wrapper, and the transcript text
//// rendering and paging every such tool repeats. Searching lives in
//// `albedo/harness/sdk/search`.

import albedo/harness/compaction
import albedo/harness/sdk/extension
import albedo/harness/sdk/history
import albedo/harness/sdk/message_content
import albedo/harness/sdk/storage
import albedo/harness/sdk/transcript
import albedo/openai_api/types
import albedo/text_scalars
import albedo_clock
import gleam/dict
import gleam/dynamic/decode
import gleam/float
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// An object schema whose properties are all simple named types.
pub fn schema(
  required: List(String),
  properties: List(#(String, String)),
) -> json.Json {
  json.object([
    #("type", json.string("object")),
    #("additionalProperties", json.bool(False)),
    #("required", json.array(required, json.string)),
    #(
      "properties",
      json.object(
        list.map(properties, fn(property) {
          #(property.0, json.object([#("type", json.string(property.1))]))
        }),
      ),
    ),
  ])
}

/// One tool whose decoded arguments reach `run` directly and whose answer is
/// text: the schema, the argument decoding, the usage reply for undecodable
/// arguments, and the no-op recover, written once. These reads are refusals
/// when they fail, never a reason to end the turn.
pub fn text(
  name: String,
  description: String,
  strict: Bool,
  required: List(String),
  properties: List(#(String, String)),
  decoder: decode.Decoder(arguments),
  usage: String,
  run: fn(extension.Context, arguments) -> Result(String, String),
) -> extension.Tool {
  extension.Tool(
    types.Tool(name, description, schema(required, properties), strict),
    fn(context, arguments) {
      case json.parse(arguments, decoder) {
        Ok(decoded) ->
          run(context, decoded)
          |> result.map(extension.text)
          |> result.map_error(extension.Refused)
        Error(_) -> Ok(extension.text(usage))
      }
    },
    fn(_) { None },
  )
}

/// The text of a transcript input, as retrieval tools show it.
pub fn row_text(input: types.Input) -> String {
  case input {
    types.User(text) -> "[user]\n" <> text
    types.UserImage(text, images) ->
      "[user with "
      <> string.join(list.map(images, image_description), ", ")
      <> "]\n"
      <> text
    types.Assistant(text) -> "[assistant]\n" <> text
    types.ToolOutput(id, output, images) ->
      "[tool "
      <> id
      <> "]\n"
      <> output
      <> string.concat(
        list.map(images, fn(image) { "\n[" <> image_description(image) <> "]" }),
      )
    types.Replay(item) -> "[assistant]\n" <> replay_text(input, item)
  }
}

/// An assistant output as a person reads it: its text and each call with its
/// arguments unescaped. Thinking is left out, since another model's reasoning
/// in a request trips Anthropic's reasoning_extraction refusal, and so are the
/// opaque fields a provider needs back and the copies of the same text it
/// repeats them in; the durable row keeps them.
fn replay_text(input: types.Input, item: types.ReplayItem) -> String {
  let text = case message_content.visible_assistant_text(input) {
    Some(text) -> [text]
    None -> []
  }
  let calls =
    list.map(message_content.calls(input), fn(call) {
      "[call " <> call.name <> "]\n" <> arguments_text(call.arguments)
    })
  case list.append(text, calls) {
    [] ->
      "(provider data only, "
      <> int.to_string(types.replay_bytes(item))
      <> " bytes)"
    parts -> string.join(parts, "\n\n")
  }
}

/// A call's arguments with each value unescaped, so code reads as code; one
/// that is not a flat object stays as the provider sent it.
fn arguments_text(arguments: String) -> String {
  let scalar =
    decode.one_of(decode.string, [
      decode.map(decode.int, int.to_string),
      decode.map(decode.float, float.to_string),
      decode.map(decode.bool, fn(flag) {
        case flag {
          True -> "true"
          False -> "false"
        }
      }),
    ])
  case json.parse(arguments, decode.dict(decode.string, scalar)) {
    Ok(fields) ->
      dict.to_list(fields)
      |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
      |> list.map(fn(field) {
        case string.contains(field.1, "\n") {
          True -> field.0 <> ":\n" <> field.1
          False -> field.0 <> ": " <> field.1
        }
      })
      |> string.join("\n")
    Error(_) -> arguments
  }
}

/// The image's type and size, and the start of its content hash, so a
/// reader can tell the same picture sent twice from two that look alike.
fn image_description(image: types.Image) -> String {
  let #(mime, width, height, _) = types.image_meta(image)
  mime
  <> " "
  <> int.to_string(width)
  <> "x"
  <> int.to_string(height)
  <> " #"
  <> text_scalars.take(types.image_identity(image), 8)
}

/// `value` cut to `maximum` scalars with an ellipsis.
pub fn excerpt(value: String, maximum: Int) -> String {
  case text_scalars.length(value) > maximum {
    True -> text_scalars.take(value, maximum) <> "…"
    False -> value
  }
}

/// The `next_offset` field of a paged answer: the next position while rows
/// remain, null at the end.
pub fn next_offset(next: Int, more: Bool) -> json.Json {
  case more {
    True -> json.int(next)
    False -> json.null()
  }
}

/// One text page of `session`'s durable transcript rows from `seq` on, or
/// through `through` when given.
pub fn transcript_read(
  ledger: storage.Storage,
  session: String,
  seq: Int,
  through: Option(Int),
  offset: Int,
  limit: Int,
) -> Result(json.Json, String) {
  use _ <- result.try(permitted(ledger, "transcript_read", session))
  use _ <- result.try(compaction.require(
    offset >= 0,
    "transcript read offset must be nonnegative",
  ))
  use _ <- result.try(compaction.require(
    option.unwrap(through, seq) >= seq,
    "transcript read through must not be before seq",
  ))
  use snapshot <- result.try(history.snapshot(ledger, session))
  use #(page, next, more) <- result.try(source_page(
    ledger,
    snapshot,
    seq,
    int.min(option.unwrap(through, snapshot.upper), snapshot.upper),
    "row",
    offset,
    limit,
  ))
  Ok(
    json.object([
      #("seq", json.int(seq)),
      #("offset", json.int(offset)),
      #("content", json.string(page)),
      #("next_offset", next_offset(next, more)),
    ]),
  )
}

type TextPage {
  TextPage(
    offset: Int,
    limit: Int,
    position: Int,
    pending: String,
    kept: List(String),
    more: Bool,
    first: Bool,
  )
}

/// Render a chronological source range without retaining its complete text.
/// Carry the final grapheme across fragments, since a trailing CR combines
/// with the next row's newline separator.
pub fn source_page(
  ledger: storage.Storage,
  snapshot: transcript.Snapshot,
  first: Int,
  last: Int,
  label: String,
  offset: Int,
  limit: Int,
) -> Result(#(String, Int, Bool), String) {
  use _ <- result.try(permitted(ledger, "source_page", snapshot.session))
  let initial =
    TextPage(offset, int.clamp(limit, 1, 8000), 0, "", [], False, True)
  use page <- result.try(
    history.fold_sources(ledger, snapshot, first, last, initial, fn(page, item) {
      let separator = case page.first {
        True -> ""
        False -> "\n\n"
      }
      let when = case item.entry.timestamp {
        Some(milliseconds) -> " · " <> albedo_clock.utc_iso(milliseconds)
        None -> ""
      }
      let text =
        separator
        <> "["
        <> label
        <> " #"
        <> int.to_string(item.source.seq)
        <> when
        <> "]\n"
        <> row_text(item.entry.input)
      let page = consume(TextPage(..page, first: False), page.pending <> text)
      case page.more {
        True -> transcript.Stop(page)
        False -> transcript.Continue(page)
      }
    }),
  )
  let page = case page.pending {
    "" -> page
    pending -> keep_grapheme(page, pending)
  }
  let content = page.kept |> list.reverse |> string.concat
  // nolint: albedo_text_scalars -- Page offsets count graphemes.
  Ok(#(content, offset + string.length(content), page.more))
}

fn consume(page: TextPage, text: String) -> TextPage {
  case string.pop_grapheme(text) {
    Error(_) -> TextPage(..page, pending: "")
    Ok(#(grapheme, "")) -> TextPage(..page, pending: grapheme)
    Ok(#(grapheme, rest)) -> {
      let page = keep_grapheme(page, grapheme)
      case page.more {
        True -> TextPage(..page, pending: "")
        False -> consume(page, rest)
      }
    }
  }
}

fn keep_grapheme(page: TextPage, grapheme: String) -> TextPage {
  case page.position < page.offset {
    True -> TextPage(..page, position: page.position + 1)
    False ->
      case page.position - page.offset < page.limit {
        True ->
          TextPage(..page, position: page.position + 1, kept: [
            grapheme,
            ..page.kept
          ])
        False -> TextPage(..page, more: True)
      }
  }
}

/// `storage.permit_session` for this module's `function`, which reads
/// `session`'s stored history (`capability.session_functions`).
fn permitted(
  ledger: storage.Storage,
  function: String,
  session: String,
) -> Result(Nil, String) {
  storage.permit_session(ledger, "albedo/harness/sdk/tool", function, session)
}
