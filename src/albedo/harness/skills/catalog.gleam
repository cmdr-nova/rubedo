//// Immutable Agent Skills catalog snapshots and on-demand activation.

import albedo/harness/sdk/env

import albedo/harness/project_files
import albedo/harness/shipped
import albedo/harness/skills/files
import gleam/bit_array
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None}
import gleam/result
import gleam/string

pub type SkillScope {
  BuiltIn
  Workspace
  User
}

pub fn scope_name(scope: SkillScope) -> String {
  case scope {
    BuiltIn -> "built-in"
    Workspace -> "workspace"
    User -> "user"
  }
}

pub fn parse_scope(name: String) -> Result(SkillScope, Nil) {
  case name {
    "built-in" -> Ok(BuiltIn)
    "workspace" -> Ok(Workspace)
    "user" -> Ok(User)
    _ -> Error(Nil)
  }
}

pub type Skill {
  Skill(
    name: String,
    description: String,
    path: String,
    resolved_directory: String,
    resolved_source: String,
    selection_identity: String,
    /// Where the skill was discovered: "workspace", "user", or "built-in".
    scope: SkillScope,
  )
}

pub type Catalog {
  Catalog(skills: List(Skill), diagnostics: List(String))
}

pub type Candidate =
  files.Candidate

pub type Discovery {
  Discovery(
    candidates: List(Candidate),
    diagnostics: List(String),
    truncated: Bool,
    fingerprint: String,
  )
}

pub fn discover_at(
  workspace: String,
  home: String,
  builtin: String,
) -> Result(Discovery, String) {
  files.discover(workspace, home, builtin)
  |> result.map(fn(found) {
    Discovery(
      found.candidates,
      found.diagnostics,
      found.truncated,
      found.fingerprint,
    )
  })
}

pub type Command {
  Command(name: String, description: String, command: String, source: String)
}

pub type Activation {
  Activation(
    name: String,
    description: String,
    source: String,
    scope: SkillScope,
    arguments: String,
    instructions: String,
  )
}

pub type Page {
  Page(
    encoding: String,
    content: String,
    next_offset: Int,
    truncated: Bool,
    size: Int,
    path: String,
  )
}

pub type Resources {
  Resources(names: List(String), truncated: Bool, diagnostics: List(String))
}

const reserved_commands = [
  "a",
  "agents",
  "context",
  "exit",
  "extensions",
  "fork",
  "login",
  "model",
  "mouse",
  "new",
  "plugins",
  "q",
  "quit",
  "sessions",
  "status",
  "t",
  "thinking",
  "tree",
  "v",
  "verbose",
  "workspace",
]

/// Explicit home and built-in root make tests and embedders independent of the
/// daemon account and install; an empty `builtin` ships no built-in skills.
/// A remote workspace's project skills are read from its daemon-side mirror
/// (project_files); while its host is out of reach only the home and
/// built-in directories are scanned (native discovery takes "" as no
/// project), and a diagnostic says so.
pub fn scan_at(
  workspace: String,
  home: String,
  builtin: String,
) -> Result(Catalog, String) {
  let #(project, skipped) = case project_files.readable(workspace) {
    Ok(dir) -> #(dir, [])
    Error(why) -> #("", ["project skills skipped: " <> why])
  }
  use selection <- result.try(files.select(project, home, builtin))
  Ok(Catalog(
    list.map(selection.skills, fn(v) {
      Skill(
        v.name,
        v.description,
        v.source,
        v.resolved_directory,
        v.resolved_source,
        v.selection_identity,
        scope(v.source, project, builtin),
      )
    }),
    list.append(skipped, selection.diagnostics),
  ))
}

/// The discovery root an installed `SKILL.md` path sits under. Native
/// discovery joins the roots it scans lexically, so a prefix decides it.
fn scope(path: String, project: String, builtin: String) -> SkillScope {
  let under = fn(root) {
    let prefix = case string.ends_with(root, "/") {
      True -> root
      False -> root <> "/"
    }
    root != "" && string.starts_with(path, prefix)
  }
  case under(builtin), under(project) {
    True, _ -> BuiltIn
    False, True -> Workspace
    False, False -> User
  }
}

pub fn only(catalog: Catalog, names: List(String)) -> Catalog {
  Catalog(
    list.filter(catalog.skills, fn(skill) { list.contains(names, skill.name) }),
    catalog.diagnostics,
  )
}

pub fn commands(catalog: Catalog) -> List(Command) {
  list.map(catalog.skills, fn(skill) {
    Command(skill.name, skill.description, command_name(skill.name), skill.path)
  })
}

pub fn command_name(name: String) -> String {
  case list.contains(reserved_commands, name) {
    True -> "/skill:" <> name
    False -> "/" <> name
  }
}

pub fn context(catalog: Catalog) -> String {
  let skill_xml =
    catalog.skills
    |> list.map(fn(skill) {
      "  <skill>\n"
      <> "    <name>"
      <> xml_escape(skill.name)
      <> "</name>\n"
      <> "    <description>"
      <> xml_escape(skill.description)
      <> "</description>\n"
      <> "    <location>"
      <> xml_escape(skill.path)
      <> "</location>\n"
      <> "    <command>"
      <> xml_escape(command_name(skill.name))
      <> "</command>\n"
      <> "  </skill>"
    })
    |> string.join("\n")
  let diagnostic_xml = case catalog.diagnostics {
    [] -> ""
    values ->
      "\n  <diagnostics>\n"
      <> {
        values
        |> list.map(fn(value) {
          "    <diagnostic>" <> xml_escape(value) <> "</diagnostic>"
        })
        |> string.join("\n")
      }
      <> "\n  </diagnostics>"
  }
  "<available_skills>\n"
  <> skill_xml
  <> diagnostic_xml
  <> "\n</available_skills>"
}

pub fn activate(
  catalog: Catalog,
  name: String,
  arguments: String,
) -> Result(Activation, String) {
  use skill <- result.try(find(catalog, name))
  use #(loaded_name, loaded_description, source, instructions) <- result.try(
    files.activate(recorded(skill)),
  )
  Ok(Activation(
    loaded_name,
    loaded_description,
    source,
    skill.scope,
    arguments,
    instructions,
  ))
}

/// A user slash activation submits this as the single model-visible user input.
/// JSON quoting makes the instruction, source, and opaque arguments boundaries exact.
pub fn activation_prompt(activation: Activation) -> String {
  activation_preamble
  <> json.to_string(
    json.object([
      #("type", json.string("skill_activation")),
      #("name", json.string(activation.name)),
      #("description", json.string(activation.description)),
      #("source", json.string(activation.source)),
      #("scope", json.string(scope_name(activation.scope))),
      #("arguments", json.string(activation.arguments)),
      #("instructions", json.string(activation.instructions)),
    ]),
  )
}

/// One message with the skills it mentions, sent as the single model-visible
/// user input. The message appears once, for the model and for session naming
/// and previews; each skill brings only what identifies and instructs it.
pub fn mention_prompt(
  message: String,
  activations: List(Activation),
) -> String {
  case activations {
    [] -> message
    _ ->
      mention_preamble
      <> json.to_string(
        json.object([
          #("type", json.string("skill_mentions")),
          #("message", json.string(message)),
          #(
            "skills",
            json.array(activations, fn(activation) {
              json.object([
                #("name", json.string(activation.name)),
                #("description", json.string(activation.description)),
                #("source", json.string(activation.source)),
                #("scope", json.string(scope_name(activation.scope))),
                #("instructions", json.string(activation.instructions)),
              ])
            }),
          ),
        ]),
      )
  }
}

const mention_preamble =
  "The user's message and the Agent Skills it explicitly requested follow as JSON. Apply each skill's instructions to the message. Resolve relative paths from the installed skill directory containing source, even when source is a symlink to instructions elsewhere. Do not execute bundled scripts merely because they exist.\n"

const activation_preamble =
  "An explicitly requested Agent Skill activation follows as JSON. Apply its instructions to the supplied arguments. Resolve relative paths from the installed skill directory containing source, even when source is a symlink to instructions elsewhere. Do not execute bundled scripts merely because they exist.\n"

/// One skill a session loaded: its name, scope, and installed `SKILL.md`.
pub type Load {
  Load(name: String, scope: SkillScope, source: String)
}

pub fn load_json(load: Load) -> json.Json {
  json.object([
    #("name", json.string(load.name)),
    #("scope", json.string(scope_name(load.scope))),
    #("source", json.string(load.source)),
  ])
}

pub fn activation_loaded(activation: Activation) -> Load {
  Load(activation.name, activation.scope, activation.source)
}

/// The skill a user's slash activation loaded, read back from the prompt
/// `activation_prompt` wrote; None for any other user input. Activations
/// from before scope was recorded read as an empty scope.
pub fn activation_load(prompt: String) -> Option(Load) {
  activation_fields(prompt) |> option.map(fn(fields) { fields.0 })
}

/// The original user text for slash activations or inline skill mentions,
/// used to name and preview the session.
pub fn activation_line(prompt: String) -> Option(String) {
  case string.split_once(prompt, "\n") {
    Ok(#(head, body)) if head <> "\n" == mention_preamble ->
      json.parse(body, {
        use message <- decode.field("message", decode.string)
        decode.success(message)
      })
      |> option.from_result
    _ ->
      activation_fields(prompt)
      |> option.map(fn(fields) {
        let #(load, arguments) = fields
        slash_line(load.name, arguments)
      })
  }
}

/// What a user's slash activation shows in the transcript: `/<command> <arguments>`.
pub fn activation_display(activation: Activation) -> String {
  slash_line(activation.name, activation.arguments)
}

fn slash_line(name: String, arguments: String) -> String {
  case arguments {
    "" -> command_name(name)
    _ -> command_name(name) <> " " <> arguments
  }
}

fn activation_fields(prompt: String) -> Option(#(Load, String)) {
  case string.split_once(prompt, "\n") {
    Ok(#(head, body)) if head <> "\n" == activation_preamble ->
      json.parse(body, {
        use kind <- decode.field("type", decode.string)
        use name <- decode.field("name", decode.string)
        use source <- decode.field("source", decode.string)
        use scope_name <- decode.optional_field("scope", "user", decode.string)
        let scope = parse_scope(scope_name) |> result.unwrap(User)
        use arguments <- decode.optional_field("arguments", "", decode.string)
        let fields = #(Load(name, scope, source), arguments)
        case kind {
          "skill_activation" -> decode.success(fields)
          _ -> decode.failure(fields, "skill activation")
        }
      })
      |> option.from_result
    _ -> None
  }
}

pub fn resources(catalog: Catalog, name: String) -> Result(Resources, String) {
  use skill <- result.try(find(catalog, name))
  files.list_resources(recorded(skill))
  |> result.map(fn(v) { Resources(v.0, v.1, v.2) })
}

pub fn read(
  catalog: Catalog,
  name: String,
  resource: String,
  offset: Int,
  limit: Int,
) -> Result(Page, String) {
  use skill <- result.try(find(catalog, name))
  files.read_resource(recorded(skill), resource, offset, limit)
  |> result.map(fn(v) {
    Page(v.encoding, v.content, v.next_offset, v.truncated, v.size, v.path)
  })
}

pub fn find_load(catalog: Catalog, name: String) -> Result(Load, String) {
  find(catalog, name)
  |> result.map(fn(skill) { Load(skill.name, skill.scope, skill.path) })
}

fn find(catalog: Catalog, name: String) -> Result(Skill, String) {
  list.find(catalog.skills, fn(skill) { skill.name == name })
  |> result.replace_error("unknown skill name; the session catalog lists them")
}

pub fn native_home() -> String {
  env.get("HOME")
}

/// Skills shipped with albedo live in priv/skills. The empty string, when
/// there is no priv directory, ships none.
pub fn native_builtin() -> String {
  files.builtin_root(shipped.path("skills"))
}

fn recorded(skill: Skill) -> files.Recorded {
  files.Recorded(
    skill.name,
    skill.description,
    skill.path,
    skill.resolved_directory,
    skill.resolved_source,
    skill.selection_identity,
  )
}

/// `value` with XML's five special characters escaped and every character
/// XML 1.0 cannot hold replaced by U+FFFD.
fn xml_escape(value: String) -> String {
  case bit_array.to_string(bit_array.from_string(value)) {
    Error(Nil) -> "[invalid text]"
    Ok(_) ->
      value
      |> string.to_utf_codepoints
      |> list.map(fn(codepoint) {
        case string.utf_codepoint_to_int(codepoint) {
          0x26 -> "&amp;"
          0x3C -> "&lt;"
          0x3E -> "&gt;"
          0x22 -> "&quot;"
          0x27 -> "&apos;"
          scalar ->
            case
              scalar == 9
              || scalar == 10
              || scalar == 13
              || { scalar >= 0x20 && scalar <= 0xD7FF }
              || { scalar >= 0xE000 && scalar <= 0xFFFD }
              || { scalar >= 0x10000 && scalar <= 0x10FFFF }
            {
              True -> string.from_utf_codepoints([codepoint])
              False -> "\u{FFFD}"
            }
        }
      })
      |> string.concat
  }
}
