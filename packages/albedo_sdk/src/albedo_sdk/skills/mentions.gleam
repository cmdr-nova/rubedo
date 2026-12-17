//// Explicit skill names in prose, excluding escapes and Markdown code.
////
//// The CLI and web composers complete names under the same rules
//// (cli/internal/tui/chat/commandmenu/mentions.go, web/src/lib/chat/skill-mentions.ts), so a
//// change here belongs in both.

import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set.{type Set}
import gleam/string

type Fence {
  Fence(mark: String, size: Int)
}

type Scan {
  Scan(fence: Option(Fence), ticks: Int, names: List(String), seen: Set(String))
}

/// Each skill name mentioned as `$name` in prose, once, in order of first mention.
pub fn names(text: String) -> List(String) {
  let scanned =
    string.split(text, "\n")
    |> list.fold(Scan(None, 0, [], set.new()), line)
  list.reverse(scanned.names)
}

fn line(state: Scan, text: String) -> Scan {
  let chars = string.to_graphemes(text)
  let #(spaces, content) = list.split_while(chars, fn(char) { char == " " })
  let indented = list.length(spaces) >= 4 || list.first(content) == Ok("\t")
  let marker = case indented {
    True -> None
    False -> fence_marker(content)
  }
  case state.fence {
    Some(open) -> line_in_fence(state, open, marker)
    None -> line_outside_fence(state, chars, indented, marker)
  }
}

fn line_in_fence(
  state: Scan,
  open: Fence,
  marker: Option(#(Fence, String)),
) -> Scan {
  case marker {
    Some(#(fence, info)) ->
      case closes_fence(open, fence, info) {
        True -> Scan(..state, fence: None)
        False -> state
      }
    None -> state
  }
}

fn closes_fence(open: Fence, fence: Fence, info: String) -> Bool {
  fence.mark == open.mark && fence.size >= open.size && info == ""
}

fn line_outside_fence(
  state: Scan,
  chars: List(String),
  indented: Bool,
  marker: Option(#(Fence, String)),
) -> Scan {
  case marker {
    Some(#(fence, _)) if state.ticks == 0 -> Scan(..state, fence: Some(fence))
    _ if indented -> state
    _ -> scan(chars, "", state)
  }
}

/// A run of three or more backticks or tildes and the trimmed text after it.
fn fence_marker(content: List(String)) -> Option(#(Fence, String)) {
  case content {
    [mark, ..] if mark == "`" || mark == "~" -> {
      let #(marks, rest) = list.split_while(content, fn(char) { char == mark })
      let size = list.length(marks)
      let info = string.trim(string.concat(rest))
      case size >= 3 {
        True -> Some(#(Fence(mark, size), info))
        False -> None
      }
    }
    _ -> None
  }
}

fn scan(chars: List(String), previous: String, state: Scan) -> Scan {
  case chars {
    [] -> state
    ["\\", escaped, ..rest] if state.ticks == 0 -> scan(rest, escaped, state)
    ["`", ..] -> scan_backticks(chars, state)
    ["$", ..rest] if state.ticks == 0 -> scan_mention(rest, previous, state)
    [char, ..rest] -> scan(rest, char, state)
  }
}

fn scan_backticks(chars: List(String), state: Scan) -> Scan {
  let #(marks, rest) = list.split_while(chars, fn(char) { char == "`" })
  let count = list.length(marks)
  let ticks = case state.ticks {
    0 -> count
    current if current == count -> 0
    current -> current
  }
  scan(rest, "`", Scan(..state, ticks:))
}

fn scan_mention(rest: List(String), previous: String, state: Scan) -> Scan {
  let #(letters, after) = list.split_while(rest, name_character)
  let name = string.concat(letters)
  let state = case
    name != "" && !attached(previous) && !set.contains(state.seen, name)
  {
    True ->
      Scan(
        ..state,
        names: [name, ..state.names],
        seen: set.insert(state.seen, name),
      )
    False -> state
  }
  scan(after, "$", state)
}

/// A dollar sign right after a word character, another dollar sign, or a
/// backslash belongs to that text (`price$x`, `$$x`, `\\$x`), not a mention.
/// Spaces and prose punctuation such as quotes, emphasis, or dashes do not.
fn attached(previous: String) -> Bool {
  previous == "$" || previous == "\\" || name_character(previous)
}

fn name_character(char: String) -> Bool {
  char != ""
  && string.contains(
    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-",
    char,
  )
}
