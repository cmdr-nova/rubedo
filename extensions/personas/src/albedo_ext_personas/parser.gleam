import albedo_file
import albedo_file/info
import albedo_sdk/compaction_prompt
import albedo_sdk/personas as ledger
import albedo_sdk/yaml
import gleam/bit_array
import gleam/bool
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Maximum byte size of a single persona Markdown file on import or export,
/// and of composed persona instructions.
pub const max_file_bytes = 1_048_576

/// A 32 KiB compaction policy can need six-byte escapes when exported as YAML.
const max_frontmatter_bytes = 212_992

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
    "" -> albedo_file.absolute(albedo_file.join(home, "personas"))
    _ -> albedo_file.join(workspace, ".albedo/personas")
  }
}

pub fn source(home: String, workspace: String, id: String) -> String {
  albedo_file.absolute(albedo_file.join(directory(home, workspace), id <> ".md"))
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
          list.map(names, fn(name) { File(scope, albedo_file.join(dir, name)) }),
        ))
      }
    }
  })
}

pub fn load(
  home: String,
  workspace: String,
  path: String,
) -> Result(ledger.Definition, String) {
  load_racing(home, workspace, path, fn() { Nil })
}

/// `load` with `after_pin` run once the persona's root has resolved, before
/// the source or any include is read, so a test can retarget a link in the
/// root then.
@internal
pub fn load_racing(
  home: String,
  workspace: String,
  path: String,
  after_pin: fn() -> Nil,
) -> Result(ledger.Definition, String) {
  use _ <- result.try(validate_text(workspace, 4096))
  use _ <- result.try(validate_text(path, 4096))
  use _ <- result.try(check(
    is_absolute(path),
    "persona import path must be absolute",
  ))
  let path = albedo_file.absolute(path)
  use _ <- result.try(check(
    extension(path) == ".md",
    "persona must be a .md file",
  ))
  use id <- result.try(file_id(path))
  let root = pin_root(home, workspace, albedo_file.dirname(path))
  after_pin()
  use source <- result.try(pinned_path(root, path))
  use data <- result.try(read_file(source, max_file_bytes))
  use #(fields, body) <- result.try(frontmatter(data))
  compose(
    root,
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
  home: String,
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
  let root = pin_root(home, workspace, albedo_file.dirname(path))
  compose(root, workspace, path, id, input)
}

/// The directory includes must stay inside, as the source spells it and as
/// it resolved once for this composition. Every read of one composition goes
/// through the pinned directory, so retargeting a link in the root while it
/// runs cannot mix files from two checkouts.
type Root {
  Root(lexical: String, pinned: String)
}

/// A root that does not resolve, such as a personal root not created yet,
/// stays as spelled: every read under it then fails as missing.
fn pin_root(home: String, workspace: String, dir: String) -> Root {
  let lexical = include_root(home, workspace, dir)
  Root(lexical, result.unwrap(albedo_file.canonicalize(lexical), lexical))
}

/// `path`, which is spelled under the root, under its pinned directory, its
/// `..` components folded as `fold` allows.
fn pinned_path(root: Root, path: String) -> Result(String, String) {
  case strip_prefix(segments(path), segments(root.lexical)) {
    Ok(relative) ->
      case fold(root.pinned, relative) {
        Ok(relative) -> Ok(albedo_file.join_all([root.pinned, ..relative]))
        Error(error) -> Error("persona source " <> unfolded(error))
      }
    Error(Nil) -> Ok(path)
  }
}

/// Why `fold` refused a path.
type Unfolded {
  /// A `..` climbs above the root.
  AboveRoot
  /// A `..` follows a symbolic link.
  ThroughLink
  /// A component before a `..` could not be looked at.
  Unchecked
}

/// The components `parts` names under the directory `pinned`, each `..`
/// folded into the component before it. The OS resolves `link/..` to the
/// parent of the link's target, not to the directory holding the link, so a
/// `..` after a symbolic link is refused rather than folded into the wrong
/// file. A missing component folds, as a not yet created `.albedo/personas`
/// does: nothing there can redirect the walk.
fn fold(pinned: String, parts: List(String)) -> Result(List(String), Unfolded) {
  fold_under(pinned, parts, [])
}

fn fold_under(
  pinned: String,
  parts: List(String),
  above: List(String),
) -> Result(List(String), Unfolded) {
  case parts, above {
    [], _ -> Ok(list.reverse(above))
    ["..", ..], [] -> Error(AboveRoot)
    ["..", ..rest], [_, ..parent] ->
      case
        info.read_link(albedo_file.join_all([pinned, ..list.reverse(above)]))
      {
        Ok(found) if found.kind == info.Symlink -> Error(ThroughLink)
        Ok(_) | Error(info.Missing) -> fold_under(pinned, rest, parent)
        Error(info.Unreadable(_)) -> Error(Unchecked)
      }
    [name, ..rest], _ -> fold_under(pinned, rest, [name, ..above])
  }
}

fn unfolded(error: Unfolded) -> String {
  case error {
    AboveRoot -> "escapes persona root"
    ThroughLink -> "uses .. after a symbolic link"
    Unchecked -> "cannot be read"
  }
}

fn compose(
  root: Root,
  workspace: String,
  path: String,
  id: String,
  input: Edit,
) -> Result(ledger.Definition, String) {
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
    string.code_unit_size(input.body) <= max_file_bytes,
    "persona body exceeds 1048576 bytes",
  ))
  use _ <- result.try(check(
    list.length(input.includes) <= 32,
    "includes must be a list of at most 32 paths",
  ))
  let dir = albedo_file.dirname(path)
  let initial_remaining = max_file_bytes - string.code_unit_size(input.body)
  use #(parts_rev, _) <- result.try(
    list.try_fold(input.includes, #([], initial_remaining), fn(state, include) {
      let #(parts, remaining) = state
      // Each include adds a "\n\n" separator before the next part or body.
      let allowed = remaining - 2
      use _ <- result.try(check(
        allowed >= 0,
        "composed persona exceeds 1048576 bytes",
      ))
      use part <- result.try(read_include(root, dir, include, allowed))
      Ok(#([part, ..parts], allowed - string.code_unit_size(part)))
    }),
  )
  let parts = list.reverse(parts_rev)
  let instructions = string.join(list.append(parts, [input.body]), "\n\n")
  use _ <- result.try(check(
    string.code_unit_size(instructions) <= max_file_bytes,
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
  use <- bool.guard(when: ok, return: Ok(Nil))
  Error(message)
}

fn list_directory(dir: String) -> Result(List(String), String) {
  case info.list(dir) {
    Ok(names) -> Ok(names)
    Error(info.Missing) -> Ok([])
    Error(info.Unreadable(reason)) -> Error(albedo_file.describe(reason))
  }
}

fn read_file(path: String, limit: Int) -> Result(String, String) {
  use file_info <- result.try(
    info.read(path)
    |> result.replace_error("persona source must be a regular file"),
  )
  use _ <- result.try(check(
    file_info.kind == info.Regular,
    "persona source must be a regular file",
  ))
  use bytes <- result.try(
    albedo_file.read_prefix(path, limit + 1)
    |> result.replace_error("cannot read persona file"),
  )
  use _ <- result.try(check(
    bit_array.byte_size(bytes) <= limit,
    "persona file exceeds byte limit",
  ))
  bit_array.to_string(bytes)
  |> result.replace_error("persona must be UTF-8")
}

fn is_absolute(path: String) -> Bool {
  string.starts_with(path, "/")
}

fn path_name(path: String) -> String {
  path
  |> string.split("/")
  |> list.filter(fn(segment) { segment != "" })
  |> list.last
  |> result.unwrap("")
}

fn extension(path: String) -> String {
  let name = path_name(path)
  case string.split(name, ".") {
    // Leading dot only (such as `.md`) or no dot has no extension.
    [_] | ["", _] -> ""
    parts ->
      case list.last(parts) {
        Ok(ext) -> "." <> ext
        Error(_) -> ""
      }
  }
}

fn basename_without_md(path: String) -> String {
  let name = path_name(path)
  case string.ends_with(name, ".md") {
    True -> {
      let bytes = <<name:utf8>>
      let prefix_bytes = bit_array.byte_size(bytes) - 3
      case bit_array.slice(bytes, 0, prefix_bytes) {
        Ok(prefix) -> result.unwrap(bit_array.to_string(prefix), name)
        Error(_) -> name
      }
    }
    False -> name
  }
}

pub fn file_id(path: String) -> Result(String, String) {
  let id = basename_without_md(path)
  use _ <- result.try(check(valid_id(id), "invalid persona filename"))
  Ok(id)
}

fn valid_id(id: String) -> Bool {
  let bytes = <<id:utf8>>
  case bytes {
    <<first, rest:bytes>> ->
      string.code_unit_size(id) <= 64 && id_char(first, False) && id_tail(rest)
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
    string.code_unit_size(value) <= limit,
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

fn read_include(
  root: Root,
  dir: String,
  path: String,
  remaining: Int,
) -> Result(String, String) {
  use _ <- result.try(validate_text(path, 4096))
  use _ <- result.try(check(
    !is_absolute(path),
    "includes must be relative paths",
  ))
  use _ <- result.try(check(
    extension(path) == ".md",
    "includes must be .md files",
  ))
  use bytes <- result.try(
    read_contained_include(root, dir, path, remaining)
    |> result.map_error(fn(err) { "include " <> path <> ": " <> err }),
  )
  use data <- result.try(
    bit_array.to_string(bytes)
    |> result.replace_error("include " <> path <> ": persona must be UTF-8"),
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

/// The directory an include must stay inside: the scope's root (the
/// workspace, or `home` for personal personas) when the source's directory
/// is spelled under it without a `..` climbing out of it, and otherwise the
/// source's own directory, so an explicitly imported file reaches only what
/// sits beside or below it. The source's own spelling decides, so a source
/// spelled `/a/link/../ws/...` is not under the workspace `/a/ws` when
/// `link` is a symbolic link elsewhere.
fn include_root(home: String, workspace: String, dir: String) -> String {
  let scope = case workspace {
    "" -> home
    _ -> workspace
  }
  case scope != "" && is_absolute(scope) {
    True ->
      case strip_prefix(segments(dir), segments(scope)) {
        Ok(rest) ->
          case stays_below(rest, 0) {
            True -> scope
            False -> dir
          }
        Error(Nil) -> dir
      }
    False -> dir
  }
}

/// Whether `parts` never climbs above where it starts, `depth` deep.
fn stays_below(parts: List(String), depth: Int) -> Bool {
  case parts {
    [] -> True
    ["..", ..] if depth == 0 -> False
    ["..", ..rest] -> stays_below(rest, depth - 1)
    [_, ..rest] -> stays_below(rest, depth + 1)
  }
}

/// The include joined to the source's directory as spelled, its `..`
/// components folded under the pinned root as `fold` allows, then read
/// through `albedo_file.read_within` from the pinned root, which resolves
/// every component and symbolic link inside it.
fn read_contained_include(
  root: Root,
  dir: String,
  path: String,
  remaining: Int,
) -> Result(BitArray, String) {
  let target = segments(albedo_file.join(dir, path))
  case strip_prefix(target, segments(root.lexical)) {
    Ok(relative) ->
      case fold(root.pinned, relative) {
        Ok([_, ..] as relative) ->
          albedo_file.read_within(
            root.pinned,
            albedo_file.join_all(relative),
            remaining,
          )
          |> result.map_error(contained_error)
        Ok([]) | Error(AboveRoot) -> Error("include escapes persona root")
        Error(error) -> Error("include " <> unfolded(error))
      }
    Error(Nil) -> Error("include escapes persona root")
  }
}

fn contained_error(error: albedo_file.ContainedError) -> String {
  case error {
    albedo_file.OutsideRoot -> "include escapes persona root"
    albedo_file.Missing | albedo_file.NotRegular ->
      "persona source must be a regular file"
    albedo_file.TooLarge -> "persona file exceeds byte limit"
    albedo_file.Unreadable(_) -> "cannot read persona file"
  }
}

/// The components of an absolute path as spelled, without empty and `.`
/// components. `..` is kept here and folded only by `fold`, which looks at
/// the component it cancels: when `link` is a symbolic link,
/// `ws/link/../rune.md` names `rune.md` beside the link's target, not
/// `ws/rune.md`.
fn segments(path: String) -> List(String) {
  path
  |> string.split("/")
  |> list.filter(fn(segment) { segment != "" && segment != "." })
}

fn strip_prefix(
  parts: List(String),
  prefix: List(String),
) -> Result(List(String), Nil) {
  case prefix, parts {
    [], rest -> Ok(rest)
    [p, ..p_rest], [part, ..rest] if p == part -> strip_prefix(rest, p_rest)
    _, _ -> Error(Nil)
  }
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
      use _ <- result.try(check(
        size + string.code_unit_size(line) <= max_frontmatter_bytes,
        "frontmatter exceeds 212992 bytes",
      ))
      case line == "---" || line == "---\r" {
        True -> {
          let yaml_text = string.join(list.reverse(acc), "\n")
          use fields <- result.try(decode_fields(yaml_text, empty))
          Ok(#(fields, string.join(rest, "\n")))
        }
        False ->
          split_front(
            rest,
            [line, ..acc],
            size + string.code_unit_size(line) + 1,
            empty,
          )
      }
    }
  }
}

fn decode_fields(yaml_text: String, empty: Fields) -> Result(Fields, String) {
  case string.trim(yaml_text) {
    "" -> Ok(empty)
    _ -> {
      use document <- result.try(parse_yaml(yaml_text))
      use pairs <- result.try(mapping_pairs(
        document,
        "frontmatter must be a mapping",
      ))
      list.try_fold(pairs, empty, apply_field)
    }
  }
}

fn parse_yaml(text: String) -> Result(yaml.Node, String) {
  yaml.parse_document(text)
  |> result.map_error(fn(error) {
    case error {
      yaml.AliasesUnsupported -> "YAML aliases are not supported"
      yaml.AnchorsUnsupported -> "YAML anchors are not supported"
      yaml.Invalid -> "invalid persona file or YAML frontmatter"
    }
  })
}

fn mapping_pairs(
  node: yaml.Node,
  invalid: String,
) -> Result(List(#(String, yaml.Node)), String) {
  case node {
    yaml.Items(entries) ->
      list.try_map(entries, fn(entry) {
        case entry {
          yaml.Pair(yaml.Text(key), value) -> Ok(#(key, value))
          _ -> Error(invalid)
        }
      })
    _ -> Error(invalid)
  }
}

fn decode_string_list(
  node: yaml.Node,
  invalid: String,
) -> Result(List(String), String) {
  case node {
    yaml.Items(entries) ->
      list.try_map(entries, fn(entry) {
        case entry {
          yaml.Text(text) -> Ok(text)
          _ -> Error(invalid)
        }
      })
    _ -> Error(invalid)
  }
}

fn apply_field(
  fields: Fields,
  pair: #(String, yaml.Node),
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
      use paths <- result.try(decode_string_list(
        value,
        "includes must be a list of at most 32 paths",
      ))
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

fn set_compaction(fields: Fields, value: yaml.Node) -> Result(Fields, String) {
  use _ <- result.try(check(
    fields.compaction == None,
    "duplicate frontmatter field",
  ))
  case value {
    yaml.Null | yaml.Text("null") ->
      Ok(Fields(..fields, compaction: Some(None)))
    yaml.Text(_) -> Error("compaction must be a mapping or null")
    _ -> decode_compaction(fields, value)
  }
}

fn decode_compaction(
  fields: Fields,
  value: yaml.Node,
) -> Result(Fields, String) {
  use pairs <- result.try(mapping_pairs(value, "compaction must be a mapping"))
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
  value: yaml.Node,
  label: String,
) -> Result(String, String) {
  use _ <- result.try(check(existing == None, "duplicate " <> label))
  case value {
    yaml.Text(text) -> Ok(text)
    _ -> Error(label <> " must be a string")
  }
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
  value: yaml.Node,
) -> Result(String, String) {
  use _ <- result.try(check(existing == None, "duplicate frontmatter field"))
  case value {
    yaml.Text(text) -> Ok(text)
    _ -> Error("metadata must be a string")
  }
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
