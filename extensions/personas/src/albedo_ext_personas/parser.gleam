import albedo_sdk/compaction_prompt
import albedo_sdk/location
import albedo_sdk/personas as ledger
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

@external(erlang, "albedo_ext_personas_ffi", "list_directory")
fn list_directory(path: String) -> Result(List(String), String)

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
    compaction: Option(Option(compaction_prompt.Policy)),
  )
}

pub type Edit {
  Edit(
    name: String,
    description: String,
    model: Option(String),
    effort: Option(String),
    body: String,
    includes: List(String),
    compaction: Option(compaction_prompt.Policy),
  )
}

/// Scope remains an exact catalog key; scanning requires a local absolute path.
pub fn validate_workspace(workspace: String) -> Result(Nil, String) {
  use _ <- result.try(validate_text(workspace, 4096))
  check(
    workspace == "" || is_absolute(workspace),
    "persona reload workspace must be an absolute local path",
  )
}

pub fn directory(home: String, workspace: String) -> String {
  case workspace {
    "" -> absolute(join_path(home, "personas"))
    _ -> join_path(workspace, ".albedo/personas")
  }
}

pub fn source(home: String, workspace: String, id: String) -> String {
  absolute(join_path(directory(home, workspace), id <> ".md"))
}

pub type Candidate {
  File(workspace: String, path: String)
  DirectoryError(path: String, message: String)
}

/// Only enumerate names here; each persona is loaded and released by the caller.
pub fn scan(
  home: String,
  workspace: String,
) -> Result(List(Candidate), String) {
  use _ <- result.try(validate_workspace(workspace))
  let scopes = case workspace {
    "" -> [""]
    _ -> ["", workspace]
  }
  list.try_fold(scopes, [], fn(files, scope) {
    let dir = directory(home, scope)
    case list_directory(dir) {
      Error(message) -> Ok([DirectoryError(dir, message), ..files])
      Ok(names) -> {
        let names = list.filter(names, fn(name) { extension(name) == ".md" })
        use _ <- result.try(check(
          list.length(files) + list.length(names) <= 200,
          "persona reload exceeds 200 source files",
        ))
        let names = list.sort(names, string.compare)
        Ok(list.append(
          files,
          list.map(names, fn(name) { File(scope, join_path(dir, name)) }),
        ))
      }
    }
  })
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
  use id <- result.try(file_id(path))
  use data <- result.try(read_file(path))
  use #(fields, body) <- result.try(frontmatter(data))
  edit(
    workspace,
    path,
    id,
    Edit(
      option.unwrap(fields.name, id),
      option.unwrap(fields.description, ""),
      fields.model,
      fields.effort,
      body,
      option.unwrap(fields.includes, []),
      option.unwrap(fields.compaction, None),
    ),
  )
}

/// Resolve includes before entering the store writer. Edits never write files.
pub fn edit(
  workspace: String,
  path: String,
  id: String,
  input: Edit,
) -> Result(ledger.Definition, String) {
  use _ <- result.try(validate_text(workspace, 4096))
  use _ <- result.try(validate_text(path, 4096))
  use _ <- result.try(check(
    is_absolute(path),
    "persona source must be absolute",
  ))
  use _ <- result.try(check(valid_id(id), "invalid persona ID"))
  use _ <- result.try(validate_text(input.name, 128))
  use _ <- result.try(check(string.trim(input.name) != "", "name is empty"))
  use _ <- result.try(validate_text(input.description, 1024))
  use _ <- result.try(validate_optional(input.model, 256))
  use _ <- result.try(validate_optional(input.effort, 64))
  use _ <- result.try(validate_compaction(input.compaction))
  use _ <- result.try(check(
    valid_model(input.model),
    "model must be provider/model",
  ))
  use _ <- result.try(check(
    string.byte_size(input.body) <= 1_048_576,
    "persona body exceeds 1048576 bytes",
  ))
  use _ <- result.try(check(
    list.length(input.includes) <= 32,
    "includes must be a list of at most 32 paths",
  ))
  use parts <- result.try(
    list.try_map(input.includes, fn(include) {
      read_include(dirname(path), include)
    }),
  )
  let instructions = string.join(list.append(parts, [input.body]), "\n\n")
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
    input.name,
    input.description,
    workspace,
    input.model,
    input.effort,
    path,
    instructions,
    input.body,
    input.includes,
    False,
    input.compaction,
  ))
}

fn check(ok: Bool, message: String) -> Result(Nil, String) {
  case ok {
    True -> Ok(Nil)
    False -> Error(message)
  }
}

pub fn file_id(path: String) -> Result(String, String) {
  let id = basename(path)
  use _ <- result.try(check(valid_id(id), "invalid persona filename"))
  Ok(id)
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
  use _ <- result.try(validate_text(path, 4096))
  use _ <- result.try(check(
    !is_absolute(path),
    "includes must be relative paths",
  ))
  use _ <- result.try(check(
    extension(path) == ".md",
    "includes must be .md files",
  ))
  use data <- result.try(
    read_file(location.normalise_absolute_path(join_path(dir, path)))
    |> result.map_error(fn(reason) { "include " <> path <> ": " <> reason }),
  )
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
  let empty = Fields(None, None, None, None, None, None)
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
      // A 32 KiB policy can need six-byte escapes when exported as YAML.
      use _ <- result.try(check(
        size + string.byte_size(line) <= 212_992,
        "frontmatter exceeds 212992 bytes",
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
      use pairs <- result.try(
        decode.run(dynamic, mapping_decoder())
        |> result.replace_error("frontmatter must be a mapping"),
      )
      list.try_fold(pairs, empty, apply_field)
    }
  }
}

fn mapping_decoder() -> decode.Decoder(List(#(String, Dynamic))) {
  decode.list({
    use entry <- decode.then(decode.dynamic)
    case dynamic.classify(entry) {
      "Array" -> {
        use key <- decode.field(0, decode.string)
        use value <- decode.field(1, decode.dynamic)
        decode.success(#(key, value))
      }
      _ -> decode.failure(#("", entry), "mapping entry")
    }
  })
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
    "compaction" -> set_compaction(fields, value)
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

fn validate_compaction(
  value: Option(compaction_prompt.Policy),
) -> Result(Nil, String) {
  case value {
    None -> Ok(Nil)
    Some(policy) -> compaction_prompt.validate(policy)
  }
}

fn set_compaction(fields: Fields, value: Dynamic) -> Result(Fields, String) {
  use _ <- result.try(check(
    fields.compaction == None,
    "duplicate frontmatter field",
  ))
  case decode.run(value, decode.optional(decode.string)) {
    Ok(None) | Ok(Some("null")) -> Ok(Fields(..fields, compaction: Some(None)))
    Ok(Some(_)) -> Error("compaction must be a mapping or null")
    Error(_) -> decode_compaction(fields, value)
  }
}

fn decode_compaction(fields: Fields, value: Dynamic) -> Result(Fields, String) {
  use pairs <- result.try(
    decode.run(value, mapping_decoder())
    |> result.replace_error("compaction must be a mapping"),
  )
  let parsed =
    list.try_fold(pairs, #(None, None), fn(acc, pair) {
      let #(mode, instructions) = acc
      case pair.0 {
        "mode" ->
          decode_text_once(mode, pair.1, "compaction mode")
          |> result.map(fn(text) { #(Some(text), instructions) })
        "instructions" ->
          decode_text_once(instructions, pair.1, "compaction instructions")
          |> result.map(fn(text) { #(mode, Some(text)) })
        _ -> Error("unknown compaction field " <> pair.0)
      }
    })
  use #(mode, instructions) <- result.try(parsed)
  use mode <- result.try(option.to_result(mode, "compaction requires mode"))
  use instructions <- result.try(option.to_result(
    instructions,
    "compaction requires instructions",
  ))
  let policy = case mode {
    "augment" ->
      Ok(compaction_prompt.Policy(compaction_prompt.Augment, instructions))
    "replace_system" ->
      Ok(compaction_prompt.Policy(compaction_prompt.ReplaceSystem, instructions))
    _ -> Error("unknown compaction mode " <> mode)
  }
  use policy <- result.try(policy)
  use _ <- result.try(compaction_prompt.validate(policy))
  Ok(Fields(..fields, compaction: Some(Some(policy))))
}

fn decode_text_once(
  existing: Option(String),
  value: Dynamic,
  label: String,
) -> Result(String, String) {
  use _ <- result.try(check(existing == None, "duplicate " <> label))
  decode.run(value, decode.string)
  |> result.replace_error(label <> " must be a string")
}

fn export_compaction(value: Option(compaction_prompt.Policy)) -> String {
  case value {
    None -> ""
    Some(policy) ->
      "compaction:\n  mode: "
      <> quote(compaction_mode(policy.mode))
      <> "\n  instructions: "
      <> yaml_quote(policy.instructions)
      <> "\n"
  }
}

fn yaml_quote(value: String) -> String {
  json.to_string(json.string(value))
}

fn compaction_mode(mode: compaction_prompt.Mode) -> String {
  case mode {
    compaction_prompt.Augment -> "augment"
    compaction_prompt.ReplaceSystem -> "replace_system"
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
  <> export_compaction(definition.compaction)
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
