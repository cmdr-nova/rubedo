import albedo_sdk/personas as ledger
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

@external(erlang, "albedo_ext_personas_ffi", "read_file")
fn read_file(path: String) -> Result(String, String)

@external(erlang, "albedo_ext_personas_ffi", "parse_yaml")
fn parse_yaml(text: String) -> Result(Dynamic, String)

@external(erlang, "albedo_ext_personas_ffi", "absolute")
fn absolute(path: String) -> String

@external(erlang, "albedo_ext_personas_ffi", "path_type")
fn is_absolute(path: String) -> Bool

@external(erlang, "albedo_ext_personas_ffi", "extension")
fn extension(path: String) -> String

@external(erlang, "albedo_ext_personas_ffi", "basename")
fn basename(path: String) -> String

@external(erlang, "albedo_ext_personas_ffi", "dirname")
fn dirname(path: String) -> String

@external(erlang, "albedo_ext_personas_ffi", "join")
fn join_path(dir: String, path: String) -> String

type Fields {
  Fields(
    name: Option(String),
    description: Option(String),
    model: Option(String),
    effort: Option(String),
    includes: Option(List(String)),
  )
}

pub fn load(
  workspace: String,
  path: String,
) -> Result(ledger.Definition, String) {
  use _ <- result.try(validate_text(workspace, 4096))
  use _ <- result.try(validate_text(path, 4096))
  use _ <- result.try(check(
    is_absolute(path),
    "persona import path must be absolute",
  ))
  let path = absolute(path)
  use _ <- result.try(check(
    extension(path) == ".md",
    "persona must be a .md file",
  ))
  let id = basename(path)
  use _ <- result.try(check(valid_id(id), "invalid persona filename"))
  use data <- result.try(read_file(path))
  use #(fields, body) <- result.try(frontmatter(data))
  let name = option.unwrap(fields.name, id)
  let description = option.unwrap(fields.description, "")
  use _ <- result.try(validate_text(name, 128))
  use _ <- result.try(check(string.trim(name) != "", "name is empty"))
  use _ <- result.try(validate_text(description, 1024))
  use _ <- result.try(validate_optional(fields.model, 256))
  use _ <- result.try(validate_optional(fields.effort, 64))
  use _ <- result.try(check(
    valid_model(fields.model),
    "model must be provider/model",
  ))
  let includes = option.unwrap(fields.includes, [])
  use _ <- result.try(check(
    list.length(includes) <= 32,
    "includes must be a list of at most 32 paths",
  ))
  use parts <- result.try(
    list.try_map(includes, fn(include) { read_include(dirname(path), include) }),
  )
  let instructions = string.join(list.append(parts, [body]), "\n\n")
  use _ <- result.try(check(
    string.byte_size(instructions) <= 1_048_576,
    "composed persona exceeds 1048576 bytes",
  ))
  use _ <- result.try(check(
    string.trim(instructions) != "",
    "persona instructions are empty",
  ))
  Ok(ledger.Definition(
    id,
    1,
    name,
    description,
    workspace,
    fields.model,
    fields.effort,
    path,
    instructions,
    False,
  ))
}

fn check(ok: Bool, message: String) -> Result(Nil, String) {
  case ok {
    True -> Ok(Nil)
    False -> Error(message)
  }
}

fn valid_id(id: String) -> Bool {
  let bytes = <<id:utf8>>
  case bytes {
    <<first, rest:bytes>> ->
      string.byte_size(id) <= 64 && id_char(first, False) && id_tail(rest)
    _ -> False
  }
}

fn id_tail(bytes: BitArray) -> Bool {
  case bytes {
    <<c, rest:bytes>> -> id_char(c, True) && id_tail(rest)
    _ -> True
  }
}

fn id_char(c: Int, extra: Bool) -> Bool {
  c >= 97 && c <= 122 || c >= 48 && c <= 57 || extra && { c == 45 || c == 95 }
}

fn validate_text(value: String, limit: Int) -> Result(Nil, String) {
  use _ <- result.try(check(
    string.byte_size(value) <= limit,
    "metadata field exceeds limit",
  ))
  check(no_controls(<<value:utf8>>), "metadata contains control characters")
}

fn no_controls(bytes: BitArray) -> Bool {
  case bytes {
    <<c, rest:bytes>> -> c >= 32 && c != 127 && no_controls(rest)
    _ -> True
  }
}

fn validate_optional(value: Option(String), limit: Int) -> Result(Nil, String) {
  case value {
    Some(value) -> validate_text(value, limit)
    None -> Ok(Nil)
  }
}

fn valid_model(model: Option(String)) -> Bool {
  case model {
    None -> True
    Some(value) ->
      case string.split_once(value, "/") {
        Ok(#(provider, model)) ->
          provider != ""
          && model != ""
          && !list.any(string.to_graphemes(value), fn(c) {
            string.trim(c) == ""
          })
        Error(_) -> False
      }
  }
}

fn read_include(dir: String, path: String) -> Result(String, String) {
  use _ <- result.try(check(
    !is_absolute(path),
    "includes must be relative paths",
  ))
  use _ <- result.try(check(
    extension(path) == ".md",
    "includes must be .md files",
  ))
  use data <- result.try(read_file(join_path(dir, path)))
  let first = case string.split_once(data, "\n") {
    Ok(#(line, _)) -> line
    Error(_) -> data
  }
  use _ <- result.try(check(
    first != "---" && first != "---\r",
    "includes are plain Markdown, not frontmatter",
  ))
  Ok(data)
}

fn frontmatter(data: String) -> Result(#(Fields, String), String) {
  let empty = Fields(None, None, None, None, None)
  case string.split(data, "\n") {
    [first, ..rest] if first == "---" || first == "---\r" ->
      split_front(rest, [], 0, empty)
    _ -> Ok(#(empty, data))
  }
}

fn split_front(
  lines: List(String),
  acc: List(String),
  size: Int,
  empty: Fields,
) -> Result(#(Fields, String), String) {
  case lines {
    [] -> Error("unclosed YAML frontmatter")
    [line, ..rest] -> {
      use _ <- result.try(check(
        size + string.byte_size(line) <= 16_384,
        "frontmatter exceeds 16384 bytes",
      ))
      case line == "---" || line == "---\r" {
        True -> {
          let yaml = string.join(list.reverse(acc), "\n")
          use fields <- result.try(decode_fields(yaml, empty))
          Ok(#(fields, string.join(rest, "\n")))
        }
        False ->
          split_front(
            rest,
            [line, ..acc],
            size + string.byte_size(line) + 1,
            empty,
          )
      }
    }
  }
}

fn decode_fields(yaml: String, empty: Fields) -> Result(Fields, String) {
  case string.trim(yaml) {
    "" -> Ok(empty)
    _ -> {
      use dynamic <- result.try(parse_yaml(yaml))
      let pair = {
        use entry <- decode.then(decode.dynamic)
        case dynamic.classify(entry) {
          "Array" -> {
            use key <- decode.field(0, decode.string)
            use value <- decode.field(1, decode.dynamic)
            decode.success(#(key, value))
          }
          _ -> decode.failure(#("", entry), "mapping entry")
        }
      }
      use pairs <- result.try(
        decode.run(dynamic, decode.list(pair))
        |> result.replace_error("frontmatter must be a mapping"),
      )
      list.try_fold(pairs, empty, apply_field)
    }
  }
}

fn apply_field(
  fields: Fields,
  pair: #(String, Dynamic),
) -> Result(Fields, String) {
  let #(key, value) = pair
  case key {
    "name" ->
      set_text(fields.name, value)
      |> result.map(fn(v) { Fields(..fields, name: Some(v)) })
    "description" ->
      set_text(fields.description, value)
      |> result.map(fn(v) { Fields(..fields, description: Some(v)) })
    "model" ->
      set_text(fields.model, value)
      |> result.map(fn(v) { Fields(..fields, model: Some(v)) })
    "effort" ->
      set_text(fields.effort, value)
      |> result.map(fn(v) { Fields(..fields, effort: Some(v)) })
    "includes" -> {
      use _ <- result.try(check(
        fields.includes == None,
        "duplicate frontmatter field",
      ))
      use paths <- result.try(
        decode.run(value, decode.list(decode.string))
        |> result.replace_error("includes must be a list of at most 32 paths"),
      )
      Ok(Fields(..fields, includes: Some(paths)))
    }
    _ -> Error("unknown frontmatter field")
  }
}

fn set_text(
  existing: Option(String),
  value: Dynamic,
) -> Result(String, String) {
  use _ <- result.try(check(existing == None, "duplicate frontmatter field"))
  decode.run(value, decode.string)
  |> result.replace_error("metadata must be a string")
}

pub fn export(definition: ledger.Definition) -> String {
  "---\nname: "
  <> quote(definition.name)
  <> "\ndescription: "
  <> quote(definition.description)
  <> "\n"
  <> export_optional("model", definition.model)
  <> export_optional("effort", definition.effort)
  <> "---\n"
  <> definition.instructions
}

fn export_optional(key: String, value: Option(String)) -> String {
  case value {
    None -> ""
    Some(value) -> key <> ": " <> quote(value) <> "\n"
  }
}

fn quote(value: String) -> String {
  "'" <> string.replace(value, "'", "''") <> "'"
}
