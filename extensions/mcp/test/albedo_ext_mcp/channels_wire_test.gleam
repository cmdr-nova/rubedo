//// The Claude Code channel contract's notification mapping: what one
//// `notifications/claude/channel` params value delivers, and how each part is
//// bounded before it is kept.

import albedo_bytes/scalars
import albedo_ext_mcp/channels_wire
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/string
import gleeunit/should

fn dynamic_of(text: String) -> Dynamic {
  case json.parse(text, decode.dynamic) {
    Ok(value) -> value
    Error(_) -> panic as "invalid test JSON"
  }
}

/// Params carrying `content` and, when there is one, `meta` as text pairs.
fn params(content: String, meta: List(#(String, String))) -> Dynamic {
  json.object([
    #("content", json.string(content)),
    #(
      "meta",
      json.object(list.map(meta, fn(pair) { #(pair.0, json.string(pair.1)) })),
    ),
  ])
  |> json.to_string
  |> dynamic_of
}

/// 1 to 20, for a meta with more pairs than a header keeps.
fn integer_range(from: Int, to: Int) -> List(Int) {
  case from > to {
    True -> []
    False -> [from, ..integer_range(from + 1, to)]
  }
}

fn body(result: Result(String, channels_wire.Refusal)) -> String {
  case result {
    Ok(body) -> body
    Error(_) -> panic as "the notification was refused"
  }
}

pub fn a_channel_notification_names_its_server_and_meta_test() -> Nil {
  channels_wire.decode(
    "fake",
    params("hello from the server", [
      #("ts", "42"),
      #("chat_id", "C1"),
    ]),
  )
  |> should.equal(Ok(
    "[mcp:fake chat_id=\"C1\" ts=\"42\"]\nhello from the server",
  ))
}

pub fn a_body_is_the_header_a_newline_and_the_content_test() -> Nil {
  channels_wire.format("fake", "build failed", [])
  |> should.equal("[mcp:fake]\nbuild failed")
  channels_wire.decode("fake", params("build failed", []))
  |> should.equal(Ok("[mcp:fake]\nbuild failed"))
}

pub fn only_identifier_keys_are_kept_test() -> Nil {
  channels_wire.decode(
    "fake",
    params("x", [
      #("chat_id", "1"),
      #("bad-key", "2"),
      #("", "3"),
      #("with.dot", "4"),
      #("日本語", "5"),
      #("under_score", "6"),
      #("digits123", "7"),
    ]),
  )
  |> should.equal(Ok(
    "[mcp:fake chat_id=\"1\" digits123=\"7\" under_score=\"6\"]\nx",
  ))
}

pub fn a_meta_value_that_is_not_text_is_dropped_test() -> Nil {
  let params =
    json.object([
      #("content", json.string("x")),
      #(
        "meta",
        json.object([#("count", json.int(3)), #("name", json.string("hi"))]),
      ),
    ])
    |> json.to_string
    |> dynamic_of
  channels_wire.decode("fake", params)
  |> should.equal(Ok("[mcp:fake name=\"hi\"]\nx"))
}

pub fn a_meta_that_is_not_an_object_adds_nothing_test() -> Nil {
  let params =
    json.object([
      #("content", json.string("x")),
      #("meta", json.array([json.string("a")], fn(value) { value })),
    ])
    |> json.to_string
    |> dynamic_of
  channels_wire.decode("fake", params) |> should.equal(Ok("[mcp:fake]\nx"))
}

pub fn a_header_keeps_at_most_sixteen_pairs_in_key_order_test() -> Nil {
  let pairs =
    list.map(integer_range(1, 20), fn(index) {
      #("k" <> int.to_string(index), "v")
    })
  let assert [header, _] =
    string.split(body(channels_wire.decode("fake", params("x", pairs))), "\n")
  let expected =
    pairs
    |> list.map(fn(pair) { pair.0 })
    |> list.sort(string.compare)
    |> list.take(channels_wire.meta_limit)
    |> list.map(fn(key) { " " <> key <> "=\"v\"" })
    |> string.concat
  header |> should.equal("[mcp:fake" <> expected <> "]")
}

pub fn a_meta_key_longer_than_the_bound_is_dropped_test() -> Nil {
  channels_wire.decode(
    "fake",
    params("x", [
      #(string.repeat("k", 65), "long"),
      #("ok", "4"),
    ]),
  )
  |> should.equal(Ok("[mcp:fake ok=\"4\"]\nx"))
}

pub fn a_meta_value_keeps_at_most_256_scalars_test() -> Nil {
  let value = string.repeat("é", 300)
  let assert [header, _] =
    string.split(
      body(channels_wire.decode("fake", params("x", [#("k", value)]))),
      "\n",
    )
  // The prefix, 256 scalars, and the closing quote and bracket.
  scalars.length(header)
  |> should.equal(scalars.length("[mcp:fake k=\"") + 256 + 2)
}

pub fn header_escaping_keeps_the_line_whole_test() -> Nil {
  let value = "a" <> "\\" <> "b" <> "\"" <> "c" <> "\n" <> "d" <> "\r" <> "e"
  let escaped =
    "a" <> "\\\\" <> "b" <> "\\\"" <> "c" <> "\\n" <> "d" <> "\\r" <> "e"
  channels_wire.escape(value) |> should.equal(escaped)
  channels_wire.format("fake", "body", [#("k", value)])
  |> should.equal("[mcp:fake k=\"" <> escaped <> "\"]\nbody")
  // A newline in a value never reaches the header line itself.
  let assert [header, content] =
    string.split(channels_wire.format("fake", "body", [#("k", value)]), "\n")
  header |> should.equal("[mcp:fake k=\"" <> escaped <> "\"]")
  content |> should.equal("body")
}

pub fn content_past_16384_scalars_is_cut_and_marked_test() -> Nil {
  let text =
    body(channels_wire.decode("fake", params(string.repeat("x", 20_000), [])))
  let assert [header, ..] = string.split(text, "\n")
  header |> should.equal("[mcp:fake]")
  string.ends_with(text, "\n[truncated]") |> should.be_true
  // The header, a newline, `content_limit` scalars, and the marker.
  scalars.length(text)
  |> should.equal(scalars.length(header) + 1 + channels_wire.content_limit + 12)
}

pub fn a_notification_without_usable_content_is_refused_test() -> Nil {
  let malformed = [
    // No params at all, as a server that pushed none sends.
    dynamic_of("null"),
    // Params that are not an object.
    dynamic_of("[\"not\", \"an\", \"object\"]"),
    // A content that is not text.
    dynamic_of("{\"content\":3}"),
    // No content at all.
    dynamic_of("{\"meta\":{\"chat_id\":\"C1\"}}"),
    // An empty content has nothing to read.
    params("", [#("chat_id", "C1")]),
  ]
  list.each(malformed, fn(value) {
    channels_wire.decode("fake", value)
    |> should.equal(Error(channels_wire.NoContent))
  })
  channels_wire.refusal_text(channels_wire.NoContent)
  |> should.equal("the notification carried no content to deliver")
}
