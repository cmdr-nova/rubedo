//// Shared python cell title extraction used by the daemon progress scanner and python extension.

import albedo/text_scalars
import gleam/string

/// Extracts a title comment from a single line, stripping '#' and leading space.
pub fn comment_title(line: String) -> Result(String, Nil) {
  case string.starts_with(line, "#") && !string.starts_with(line, "#!") {
    False -> Error(Nil)
    True -> {
      let stripped = strip_hashes(line)
      let title = case string.starts_with(stripped, " ") {
        True -> string.drop_start(stripped, 1)
        False -> stripped
      }
      case string.trim(title) {
        "" -> Error(Nil)
        cleaned -> Ok(cleaned)
      }
    }
  }
}

/// Recursively drops leading '#' characters.
pub fn strip_hashes(text: String) -> String {
  case string.starts_with(text, "#") {
    True -> strip_hashes(string.drop_start(text, 1))
    False -> text
  }
}

/// Scans source lines and extracts the cell's title or first nonempty code line.
pub fn scan_title(lines: List(String), fallback: String) -> String {
  case lines {
    [] -> fallback
    [raw, ..rest] -> {
      let line = string.trim(raw)
      case line {
        "" -> scan_title(rest, fallback)
        _ -> {
          let is_comment = string.starts_with(line, "#")
          case fallback, is_comment, comment_title(line) {
            "", _, Ok(title) -> title
            "", False, _ -> line
            "", True, _ -> scan_title(rest, line)
            _, False, _ -> line
            _, True, _ -> scan_title(rest, fallback)
          }
        }
      }
    }
  }
}

/// The cell's title comment or first nonempty code line, cut to 120 graphemes.
pub fn first_line(source: String) -> String {
  scan_title(string.split(source, "\n"), "")
  |> text_scalars.take(120)
}
