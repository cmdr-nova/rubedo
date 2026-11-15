//// Python cell source that shows token-stream corruption, and replay items
//// with that source elided, so corrupted tool-call output does not poison
//// later requests. `python` is the kernel's cell tool,
//// `albedo/harness/kernel/tool.name`.
////
//// Lines split and trim by bytes and Unicode characters exactly as OTP's
//// `binary` and `string` modules do, so the verdict matches across releases.

import albedo/harness/sdk/protect
import albedo/openai_api/fields
import albedo/openai_api/types.{type ReplayItem}
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import gleam/string

const elided_note =
  "# [cell source elided: contained degenerate token/newline corruption; rely on the tool result]"

/// Whether a python cell's source shows token-stream corruption: null bytes,
/// repeated-line collapse, or newline-escape prefixes (`\nn`, `u32`, `gpui`).
pub fn python_source(code: String) -> Bool {
  case has_bytes(code, "\u{0}") {
    True -> True
    False -> {
      let lines = split(code, "\n", [Global])
      corrupted_prefixes(lines, 0) >= 2 || has_repeated_lines(lines)
    }
  }
}

fn corrupted_prefixes(lines: List(String), count: Int) -> Int {
  case lines {
    _ if count >= 2 -> count
    [line, ..rest] ->
      case has_corrupted_prefix(trim(line, Trailing, "\r")) {
        True -> corrupted_prefixes(rest, count + 1)
        False -> corrupted_prefixes(rest, count)
      }
    [] -> count
  }
}

fn has_corrupted_prefix(line: String) -> Bool {
  case strip_corrupted_prefix(line) {
    Ok("  " <> rest) -> trim(rest, Leading, " ") != ""
    Ok(rest) -> trim(rest, Trailing, " \t") == "}"
    Error(Nil) -> False
  }
}

fn strip_corrupted_prefix(line: String) -> Result(String, Nil) {
  case line {
    "n" <> rest -> Ok(trim(rest, Leading, "n"))
    "u00004e" <> rest | "u32" <> rest | "u33" <> rest | "u4e" <> rest ->
      Ok(rest)
    "gpui" <> rest -> Ok(strip_gpui(rest))
    _ -> Error(Nil)
  }
}

fn strip_gpui(rest: String) -> String {
  case rest {
    "gpui" <> rest -> strip_gpui(rest)
    "gpu" <> rest -> rest
    _ -> rest
  }
}

fn has_repeated_lines(lines: List(String)) -> Bool {
  let kept =
    list.filter_map(lines, fn(line) {
      let trimmed = trim(line, Both, " \t\r")
      case string.byte_size(trimmed) > 20 && !string.starts_with(trimmed, "#") {
        True -> Ok(normalize_counters(trimmed))
        False -> Error(Nil)
      }
    })
  has_repeated_run(kept) || has_repeated_pairs(kept)
}

fn has_repeated_run(lines: List(String)) -> Bool {
  case lines {
    [a, b, c, d, ..] if a == b && b == c && c == d -> True
    [_, ..rest] -> has_repeated_run(rest)
    [] -> False
  }
}

fn has_repeated_pairs(lines: List(String)) -> Bool {
  case lines {
    [a, b, c, d, e, f, ..] if a == c && c == e && b == d && d == f -> True
    [_, ..rest] -> has_repeated_pairs(rest)
    [] -> False
  }
}

// Drops a one-digit counter suffix from each word, so `cell1` and `cell2`
// count as the same line.
fn normalize_counters(line: String) -> String {
  re_replace(line, "\\b([A-Za-z_]+)[0-9A-F]\\b", "\\1", [Global])
  |> iolist_to_string
}

/// `item` with any degenerate python tool call source replaced by a short
/// marker. Other items are returned as they are.
pub fn elide_item(item: ReplayItem) -> ReplayItem {
  let protocol = types.replay_protocol(item)
  case elide_value(protocol, types.replay_value(item)) {
    Ok(updated) -> types.replay_item(protocol, updated)
    Error(Nil) -> item
  }
}

fn elide_value(
  protocol: types.Protocol,
  value: Dynamic,
) -> Result(Dynamic, Nil) {
  case protocol {
    types.Responses -> {
      use <- fields.require(
        fields.string(value, "type") == Ok("function_call")
        && fields.string(value, "name") == Ok("python"),
      )
      case fields.string(value, "arguments") {
        Ok(arguments) ->
          elide_arguments(arguments)
          |> result.map(fn(arguments) {
            put(value, "arguments", dynamic.string(arguments))
          })
        Error(Nil) -> Error(Nil)
      }
    }
    types.ChatCompletions ->
      case fields.list(value, "tool_calls") {
        Ok(calls) ->
          case elide_calls(calls, False, []) {
            Ok(calls) ->
              Ok(
                elide_converse_details(put(
                  value,
                  "tool_calls",
                  dynamic.list(calls),
                )),
              )
            Error(Nil) -> Error(Nil)
          }
        Error(Nil) -> Error(Nil)
      }
  }
}

fn elide_calls(
  calls: List(Dynamic),
  changed: Bool,
  kept: List(Dynamic),
) -> Result(List(Dynamic), Nil) {
  case calls {
    [] if changed -> Ok(list.reverse(kept))
    [] -> Error(Nil)
    [call, ..rest] ->
      case elide_call(call) {
        Ok(call) -> elide_calls(rest, True, [call, ..kept])
        Error(Nil) -> elide_calls(rest, changed, [call, ..kept])
      }
  }
}

fn elide_call(call: Dynamic) -> Result(Dynamic, Nil) {
  case fields.object(call, "function") {
    Ok(function) -> {
      use <- fields.require(fields.string(function, "name") == Ok("python"))
      case fields.string(function, "arguments") {
        Ok(arguments) ->
          elide_arguments(arguments)
          |> result.map(fn(arguments) {
            put(
              call,
              "function",
              put(function, "arguments", dynamic.string(arguments)),
            )
          })
        Error(Nil) -> Error(Nil)
      }
    }
    Error(Nil) -> Error(Nil)
  }
}

fn elide_converse_details(value: Dynamic) -> Dynamic {
  case fields.list(value, "reasoning_details") {
    Ok(details) ->
      put(
        value,
        "reasoning_details",
        dynamic.list(list.map(details, elide_converse_detail)),
      )
    Error(Nil) -> value
  }
}

fn elide_converse_detail(detail: Dynamic) -> Dynamic {
  case
    fields.string(detail, "type") == Ok("bedrock_converse"),
    fields.list(detail, "blocks")
  {
    True, Ok(blocks) ->
      put(
        detail,
        "blocks",
        dynamic.list(list.map(blocks, elide_converse_block)),
      )
    _, _ -> detail
  }
}

fn elide_converse_block(block: Dynamic) -> Dynamic {
  let elided = {
    use tool_use <- result.try(fields.object(block, "toolUse"))
    use <- fields.require(fields.string(tool_use, "name") == Ok("python"))
    use input <- result.try(fields.object(tool_use, "input"))
    use code <- result.try(fields.string(input, "code"))
    use <- fields.require(python_source(code))
    let input = put(input, "code", dynamic.string(elided_code(code)))
    Ok(put(block, "toolUse", put(tool_use, "input", input)))
  }
  case elided {
    Ok(block) -> block
    Error(Nil) -> block
  }
}

// Arguments that are a JSON object with degenerate string `code`, re-encoded
// with that code elided. Arguments that cannot be re-encoded stay as they
// are: a first comment cut at 200 bytes can split a multibyte character, and
// OTP's `json:encode` raises on the invalid UTF-8.
fn elide_arguments(arguments: String) -> Result(String, Nil) {
  case protect.attempt(fn() { elide_parsed_arguments(arguments) }) {
    Ok(elided) -> elided
    Error(_) -> Error(Nil)
  }
}

fn elide_parsed_arguments(arguments: String) -> Result(String, Nil) {
  case json.parse(arguments, decode.dynamic) {
    Ok(object) -> {
      use code <- result.try(fields.string(object, "code"))
      use <- fields.require(python_source(code))
      put(object, "code", dynamic.string(elided_code(code)))
      |> json_encode
      |> iolist_to_string
      |> Ok
    }
    Error(_) -> Error(Nil)
  }
}

fn elided_code(code: String) -> String {
  case first_comment_line(split(code, "\n", [Global])) {
    "" -> elided_note
    comment -> comment <> "\n" <> elided_note
  }
}

// The first non-blank line when it is a comment, cut to 200 bytes.
fn first_comment_line(lines: List(String)) -> String {
  case lines {
    [line, ..rest] -> {
      let comment = trim(line, Both, " \t\r")
      case comment {
        "" -> first_comment_line(rest)
        "#" <> _ ->
          case has_bytes(comment, "\u{0}") {
            True -> ""
            False ->
              binary_part(comment, 0, int.min(string.byte_size(comment), 200))
          }
        _ -> ""
      }
    }
    [] -> ""
  }
}

// Whether `text` holds the bytes of `part`. `string.contains` matches whole
// grapheme clusters, and a NUL byte must count wherever it is.
fn has_bytes(text: String, part: String) -> Bool {
  binary_match(text, part) != coerce(Nomatch)
}

type Nomatch {
  Nomatch
}

@external(erlang, "binary", "match")
fn binary_match(subject: String, pattern: String) -> Dynamic

fn put(object: Dynamic, key: String, value: Dynamic) -> Dynamic {
  let map: Dict(String, Dynamic) = coerce(object)
  coerce(dict.insert(map, key, value))
}

fn trim(text: String, direction: Direction, characters: String) -> String {
  string_trim(text, direction, string.to_utf_codepoints(characters))
}

type Direction {
  Leading
  Trailing
  Both
}

type Option {
  Global
}

// OTP's `string:trim/3`, which removes whole grapheme clusters from the
// listed characters.
@external(erlang, "string", "trim")
fn string_trim(
  text: String,
  direction: Direction,
  characters: List(UtfCodepoint),
) -> String

@external(erlang, "binary", "split")
fn split(text: String, pattern: String, options: List(Option)) -> List(String)

@external(erlang, "binary", "part")
fn binary_part(text: String, start: Int, length: Int) -> String

@external(erlang, "re", "replace")
fn re_replace(
  text: String,
  pattern: String,
  replacement: String,
  options: List(Option),
) -> Dynamic

@external(erlang, "json", "encode")
fn json_encode(value: Dynamic) -> Dynamic

@external(erlang, "erlang", "iolist_to_binary")
fn iolist_to_string(data: Dynamic) -> String

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b
