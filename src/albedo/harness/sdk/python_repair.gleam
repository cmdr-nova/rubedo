//// The python tool's replay repair. A model whose token stream corrupts can
//// write cell source full of null bytes, collapsed repeated lines, or
//// newline-escape prefixes; sent back in later requests, that source keeps
//// the corruption going. The host applies `replay_item` to replay items it
//// projects and to the calls a turn sends back, and the kernel's python
//// tool skips the repair note for an unstarted degenerate cell. The repair
//// replaces the cell's `code` with a short note, keeping its first comment
//// line, and leaves every other call and item as it was
//// (`replay.rewrite_tool_input`).
////
//// Lines split and trim by bytes and Unicode characters exactly as OTP's
//// `binary` and `string` modules do, so the verdict matches across releases.

import albedo/openai_api/fields
import albedo/openai_api/replay
import albedo/openai_api/types.{type Input, type ReplayItem}
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/list
import gleam/result
import gleam/string

/// The kernel's cell tool, `albedo/harness/kernel/tool.name`, whose calls
/// the repair reads.
pub const tool = "python"

const elided_note =
  "# [cell source elided: contained degenerate token/newline corruption; rely on the tool result]"

/// `item` with the source of each degenerate python call elided.
pub fn replay_item(item: ReplayItem) -> ReplayItem {
  replay.rewrite_tool_input(item, tool, repair)
}

/// `input` with `replay_item` applied when it is a replay item.
pub fn input(input: Input) -> Input {
  case input {
    types.Replay(item) -> types.Replay(replay_item(item))
    other -> other
  }
}

/// A python call's decoded input with degenerate `code` elided, or
/// `Error(Nil)` when its code is fine or missing.
pub fn repair(input: Dynamic) -> Result(Dynamic, Nil) {
  use code <- result.try(fields.string(input, "code"))
  use <- fields.require(python_source(code))
  Ok(put(input, "code", dynamic.string(elided_code(code))))
}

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

@external(erlang, "erlang", "iolist_to_binary")
fn iolist_to_string(data: Dynamic) -> String

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b
