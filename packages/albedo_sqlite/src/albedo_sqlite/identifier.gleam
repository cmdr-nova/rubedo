//// Identifier slots for SQL whose schema supplies table or column names.

import gleam/bit_array
import gleam/string

/// An identifier that satisfies the transfer schema's name grammar.
pub opaque type Identifier {
  Identifier(String)
}

/// Parses an ASCII name that starts with a letter or underscore and may contain digits.
pub fn parse(name: String) -> Result(Identifier, String) {
  case bit_array.from_string(name) {
    <<first, rest:bytes>>
      if first == 95
      || { first >= 65 && first <= 90 }
      || { first >= 97 && first <= 122 }
    ->
      case trailing(rest) {
        True -> Ok(Identifier(name))
        False -> Error("invalid transfer SQL identifier")
      }
    _ -> Error("invalid transfer SQL identifier")
  }
}

fn trailing(bytes: BitArray) -> Bool {
  case bytes {
    <<>> -> True
    <<byte, rest:bytes>> ->
      {
        byte == 95
        || { byte >= 65 && byte <= 90 }
        || { byte >= 97 && byte <= 122 }
        || { byte >= 48 && byte <= 57 }
      }
      && trailing(rest)
    _ -> False
  }
}

/// Quotes SQLite schema names, including names outside the transfer grammar.
pub fn quote(name: String) -> String {
  "\"" <> string.replace(name, "\"", "\"\"") <> "\""
}

/// The unchanged name used in bound metadata queries and transfer manifests.
pub fn name(identifier: Identifier) -> String {
  let Identifier(name) = identifier
  name
}

pub fn sql(identifier: Identifier) -> String {
  "\"" <> name(identifier) <> "\""
}
