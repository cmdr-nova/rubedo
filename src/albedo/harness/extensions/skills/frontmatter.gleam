//// Skill metadata policy. Native code only reads bounded bytes and adapts yamerl terms.

import albedo/text_scalars
import gleam/bit_array
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const max_frontmatter_bytes = 65_536

/// The lossless subset of yamerl's failsafe terms needed at this boundary.
/// Lists deliberately retain the distinction between characters and pairs:
/// yamerl uses lists for strings, sequences, and mappings, including empty ones.
pub type Yaml {
  Items(List(Yaml))
  Pair(Yaml, Yaml)
  Character(Int)
  Other
}

@external(erlang, "albedo_skills_frontmatter", "read_prefix")
fn read_prefix(path: String, limit: Int) -> Result(BitArray, String)

@external(erlang, "albedo_skills_frontmatter", "parse_yaml")
fn parse_yaml(yaml: BitArray) -> Result(List(Yaml), String)

/// Read one resolved instruction file, using the installed directory when name
/// is absent. Both discovery and selected-skill revalidation use this policy.
pub fn read(
  path: String,
  directory_name: String,
) -> Result(#(String, String), String) {
  use bytes <- result.try(read_prefix(path, max_frontmatter_bytes + 1))
  parse(bytes, directory_name)
}

/// Parse an already bounded prefix. The body need not be UTF-8, and is never
/// passed to the YAML parser.
pub fn parse(
  bytes: BitArray,
  directory_name: String,
) -> Result(#(String, String), String) {
  use yaml <- result.try(extract(bytes))
  use documents <- result.try(parse_yaml(yaml))
  case documents {
    [Items(document)] -> metadata(document, directory_name)
    _ -> Error("frontmatter must contain one YAML mapping")
  }
}

fn extract(bytes: BitArray) -> Result(BitArray, String) {
  case bytes {
    <<>> -> Error("empty SKILL.md")
    _ -> {
      let #(first, rest) = line(bytes, bytes, 0)
      case delimiter(first) {
        True -> find_end(rest, [], bit_array.byte_size(first) + 1)
        False -> Error("SKILL.md must begin with YAML frontmatter")
      }
    }
  }
}

// Slice the original binary rather than copying a line one byte at a time.
fn line(
  original: BitArray,
  remaining: BitArray,
  size: Int,
) -> #(BitArray, BitArray) {
  case remaining {
    <<10, rest:bytes>> -> {
      let assert <<prefix:bytes-size(size), _:bytes>> = original
      #(prefix, rest)
    }
    <<_, rest:bytes>> -> line(original, rest, size + 1)
    _ -> #(original, <<>>)
  }
}

fn delimiter(line: BitArray) -> Bool {
  line == <<"---":utf8>> || line == <<"---\r":utf8>>
}

fn find_end(
  remaining: BitArray,
  lines: List(BitArray),
  bytes: Int,
) -> Result(BitArray, String) {
  // binary:split includes a final empty line, which also counts its newline
  // in the original boundary check. Preserve that diagnostic at the limit.
  let #(next, rest) = line(remaining, remaining, 0)
  let total = bytes + bit_array.byte_size(next) + 1
  case total > max_frontmatter_bytes, delimiter(next), remaining {
    True, _, _ -> Error("YAML frontmatter exceeds 65536 bytes")
    False, True, _ -> Ok(lines |> list.reverse |> bit_array.concat)
    False, False, <<>> ->
      Error("YAML frontmatter is not closed within 65536 bytes")
    False, False, _ -> {
      let separator = case lines {
        [] -> <<>>
        _ -> <<10>>
      }
      find_end(rest, [next, separator, ..lines], total)
    }
  }
}

fn metadata(
  document: List(Yaml),
  directory_name: String,
) -> Result(#(String, String), String) {
  use fields <- result.try(
    list.try_map(document, fn(node) {
      case node {
        Pair(key, value) -> Ok(#(key, value))
        _ -> Error("frontmatter must be a YAML mapping")
      }
    }),
  )
  let names = values(fields, "name")
  let descriptions = values(fields, "description")
  use #(name, description) <- result.try(case names, descriptions {
    [Items(name)], [Items(description)] ->
      validate(Some(Items(name)), Items(description))
    _, [] -> Error("frontmatter is missing description")
    [], [Items(description)] -> validate(None, Items(description))
    [_], [_] -> Error("name and description must be YAML strings")
    _, _ -> Error("frontmatter has duplicate name or description fields")
  })
  case name {
    Some(name) -> Ok(#(name, description))
    None ->
      case valid_name(directory_name) {
        True -> Ok(#(directory_name, description))
        False -> Error("directory name is not a valid skill name")
      }
  }
}

fn values(fields: List(#(Yaml, Yaml)), name: String) -> List(Yaml) {
  let key =
    Items(
      name
      |> string.to_utf_codepoints
      |> list.map(fn(point) { Character(string.utf_codepoint_to_int(point)) }),
    )
  fields
  |> list.filter(fn(field) { field.0 == key })
  |> list.map(fn(field) { field.1 })
}

fn validate(
  name: Option(Yaml),
  description: Yaml,
) -> Result(#(Option(String), String), String) {
  use name <- result.try(case name {
    None -> Ok(None)
    Some(value) -> characters(value) |> result.map(Some)
  })
  use description <- result.try(characters(description))
  let description = string.trim(description)
  let name_valid = case name {
    None -> True
    Some(value) -> valid_name(value)
  }
  case
    name_valid,
    description != "" && text_scalars.length(description) <= 1024
  {
    True, True -> Ok(#(name, description))
    False, _ -> Error("frontmatter name is invalid")
    _, False -> Error("frontmatter description is invalid")
  }
}

// Preserve yamerl's chardata compatibility, including nested string lists.
fn characters(node: Yaml) -> Result(String, String) {
  case node {
    Character(value) ->
      string.utf_codepoint(value)
      |> result.map(fn(point) { string.from_utf_codepoints([point]) })
      |> result.replace_error("frontmatter strings must be valid UTF-8")
    Items(items) -> list.try_map(items, characters) |> result.map(string.concat)
    _ -> Error("frontmatter strings must be valid UTF-8")
  }
}

fn valid_name(name: String) -> Bool {
  string.byte_size(name) >= 1
  && string.byte_size(name) <= 64
  && name_characters(<<name:utf8>>, False)
}

fn name_characters(bytes: BitArray, after_alphanumeric: Bool) -> Bool {
  case bytes {
    <<>> -> after_alphanumeric
    // Preserve the old regex's `$` anchor, which accepts a terminal LF.
    <<10>> -> after_alphanumeric
    <<45, rest:bytes>> if after_alphanumeric -> name_characters(rest, False)
    <<char, rest:bytes>>
      if char >= 97 && char <= 122 || char >= 48 && char <= 57
    -> name_characters(rest, True)
    _ -> False
  }
}
