//// Shared python cell title extraction used by the daemon progress scanner and python extension.

import albedo/text_scalars
import gleam/option.{type Option, None, Some}
import gleam/string

/// Cleans a first line into a title: if it starts with '#', strips leading '#'
/// and spaces and trims surrounding whitespace.
pub fn clean_title(line: String) -> String {
  case string.starts_with(line, "#") {
    True -> strip_hashes(line) |> string.trim
    False -> line
  }
}

/// Recursively drops leading '#' characters.
pub fn strip_hashes(text: String) -> String {
  case string.starts_with(text, "#") {
    True -> strip_hashes(text_scalars.drop(text, 1))
    False -> text
  }
}

/// Finds the first non-blank line of source code and extracts its title.
pub fn line_title(source: String) -> Option(String) {
  first_non_blank(string.split(source, "\n"))
  |> option.map(clean_title)
  |> option.then(fn(title) {
    case title {
      "" -> None
      _ -> Some(title)
    }
  })
}

fn first_non_blank(lines: List(String)) -> Option(String) {
  case lines {
    [] -> None
    [raw, ..rest] -> {
      let line = string.trim(raw)
      case line {
        "" -> first_non_blank(rest)
        _ -> Some(line)
      }
    }
  }
}

/// The cell's title comment or first nonempty code line, cut to 120 graphemes.
pub fn first_line(source: String) -> String {
  line_title(source)
  |> option.unwrap("")
  |> text_scalars.take(120)
}
