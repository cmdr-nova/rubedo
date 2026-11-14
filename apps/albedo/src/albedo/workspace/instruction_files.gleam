//// Instruction file discovery, selection, prompt precedence, and rendering.

import albedo/settings/capability_preferences
import albedo_bytes/digest
import albedo_bytes/term_codec
import albedo_env
import albedo_file
import albedo_file/info as file_info
import albedo_protect
import albedo_sdk/capabilities
import albedo_sdk/file_fingerprint
import albedo_sdk/priv
import albedo_sdk/settings
import albedo_sdk/storage
import gleam/bit_array
import gleam/crypto
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Selection {
  First
  All
}

type Location {
  ProjectRoot
  ProjectAgents
  ProjectAlbedo
  GlobalAgents
  GlobalAlbedo
  Builtin
}

type Candidate {
  Candidate(location: Location, display: String, path: String)
}

pub type InspectedFile {
  InspectedFile(
    id: String,
    key: String,
    display: String,
    path: String,
    valid: Bool,
    diagnostic: Option(String),
  )
}

pub type Discovery {
  Discovery(candidates: List(InspectedFile), fingerprint: String)
}

/// Inspect all discovered files without applying preferences or preparing context.
pub fn inspect_at(
  workspace: String,
  home: String,
) -> Result(Discovery, String) {
  use files <- result.try(discover_instructions(workspace, home))
  let inspected = list.map(files, inspect_file)
  let fingerprint =
    term_codec.encode(inspected)
    |> digest.sha256
    |> bit_array.base16_encode
  Ok(Discovery(list.map(inspected, fn(file) { file.0 }), fingerprint))
}

/// A file as the catalog lists it, and what it looked like when inspected.
fn inspect_file(
  file: Candidate,
) -> #(
  InspectedFile,
  #(Result(file_info.Info, file_info.Error), Result(BitArray, Nil)),
) {
  let key = scope(file.location) <> ":" <> file.display
  let absolute = absname(file.path)
  let id = "instructions:" <> key <> ":" <> absolute
  let inspected = fn(valid, diagnostic) {
    InspectedFile(id, key, file.display, absolute, valid, diagnostic)
  }
  case read_text(file, Some(max_file_bytes)) {
    Ok(text) -> #(
      inspected(True, None),
      #(
        file_fingerprint.identity(file.path),
        Ok(digest.sha256(bit_array.from_string(text))),
      ),
    )
    Error(Skipped(message)) | Error(Failed(message)) -> #(
      inspected(False, Some(message)),
      unchanged(file.path),
    )
  }
}

/// The identity and contents hash of a file that could not be loaded.
fn unchanged(
  path: String,
) -> #(Result(file_info.Info, file_info.Error), Result(BitArray, Nil)) {
  case file_fingerprint.fingerprint(path, max_file_bytes) {
    file_fingerprint.Contents(info, digest) -> #(Ok(info), digest)
    file_fingerprint.NotRegular(info) -> #(Ok(info), Error(Nil))
    file_fingerprint.Unavailable(reason) -> #(Error(reason), Error(Nil))
  }
}

/// What the runtime compares to tell whether a session's instruction and
/// prompt files changed, without reading them as text.
pub opaque type Inputs {
  Inputs(
    instructions: Result(List(#(String, file_fingerprint.Fingerprint)), String),
    prompts: List(#(String, Result(List(#(String, PromptFingerprint)), String))),
  )
}

type PromptFingerprint {
  /// A regular file's identity and the SHA-256 of all its bytes.
  Prompt(identity: file_info.Info, digest: Result(BitArray, Nil))
  /// Something else, or nothing readable, at the path.
  NoPrompt(identity: Result(file_info.Info, file_info.Error))
}

/// Content facts for retaining an unchanged discovery observation.
pub fn inputs(workspace: String, home: String, legacy_prompts: Bool) -> Inputs {
  let instructions =
    discover_instructions(workspace, home)
    |> result.map(
      list.map(_, fn(file) {
        #(file.path, file_fingerprint.fingerprint(file.path, max_file_bytes))
      }),
    )
  let prompts = case legacy_prompts {
    True ->
      list.map(["SYSTEM.md", "APPEND_SYSTEM.md"], fn(name) {
        #(
          name,
          discover_named(workspace, home, name)
            |> result.map(
              list.map(_, fn(file) {
                #(file.path, prompt_fingerprint(file.path))
              }),
            ),
        )
      })
    False -> []
  }
  Inputs(instructions, prompts)
}

/// Prompt files may be large, so this hashes them in bounded chunks instead
/// of holding another whole copy for every observation.
fn prompt_fingerprint(path: String) -> PromptFingerprint {
  case file_info.read(path) {
    Ok(file_info.Info(kind: file_info.Regular, size:, ..) as info) ->
      Prompt(info, hash_file(path, size + 1))
    Ok(info) -> NoPrompt(Ok(info))
    Error(reason) -> NoPrompt(Error(reason))
  }
}

const hash_chunk_bytes = 65_536

/// The SHA-256 of at most `limit` bytes of `path`, read through one open
/// descriptor so the bytes all come from the same file.
fn hash_file(path: String, limit: Int) -> Result(BitArray, Nil) {
  case open_file(path, [Read, Binary, Raw]) {
    Error(_) -> Error(Nil)
    Ok(io) -> {
      let hashed = hash_chunks(io, limit, crypto.new_hasher(crypto.Sha256))
      let _ = close_file(io)
      hashed
    }
  }
}

fn hash_chunks(
  io: File,
  remaining: Int,
  hasher: crypto.Hasher,
) -> Result(BitArray, Nil) {
  case remaining {
    0 -> Ok(crypto.digest(hasher))
    _ -> {
      let answer = read_chunk(io, int.min(remaining, hash_chunk_bytes))
      case answer == atom.to_dynamic(atom.create("eof")) {
        True -> Ok(crypto.digest(hasher))
        False ->
          case decode.run(answer, ok_bytes()) {
            Ok(bytes) ->
              hash_chunks(
                io,
                remaining - bit_array.byte_size(bytes),
                crypto.hash_chunk(hasher, bytes),
              )
            Error(_) -> Error(Nil)
          }
      }
    }
  }
}

/// `{ok, Bytes}` from `file:read`.
fn ok_bytes() -> decode.Decoder(BitArray) {
  use tag <- decode.field(0, atom.decoder())
  use bytes <- decode.field(1, decode.bit_array)
  case tag == atom.create("ok") {
    True -> decode.success(bytes)
    False -> decode.failure(bytes, "ok")
  }
}

type File

/// `file:open` modes, which these constructors spell as Erlang atoms.
type Mode {
  Read
  Binary
  Raw
}

@external(erlang, "file", "open")
fn open_file(path: String, modes: List(Mode)) -> Result(File, Dynamic)

@external(erlang, "file", "read")
fn read_chunk(io: File, size: Int) -> Dynamic

@external(erlang, "file", "close")
fn close_file(io: File) -> Dynamic

type ReadLimit {
  Instructions
  Prompts
}

/// Project root, project .agents/, project .albedo/, then the two home
/// directories, in that order. `First` selects the highest-priority match;
/// `All` concatenates matches. Missing files return `None`. Named prompt files
/// have no size limit; ordinary instruction files retain their 1 MiB limit.
pub fn named(
  project: Result(String, String),
  home: String,
  name: String,
  selection: Selection,
) -> Result(Option(String), String) {
  use files <- result.try(discover_named(result.unwrap(project, ""), home, name))
  let files = ordered(files)
  let selected = case selection {
    First -> list.take(files, 1)
    All -> files
  }
  use #(loaded, _) <- result.try(read(selected, Prompts))
  case loaded {
    [] -> Ok(None)
    _ -> Ok(Some(string.join(list.map(loaded, fn(file) { file.1 }), "\n\n")))
  }
}

/// The user's home directory, whose `.agents` and `.albedo` hold global files.
pub fn home() -> String {
  albedo_env.get("HOME")
}

/// The selected files' context and any warnings about skipped files.
pub fn load_selected(
  project: Result(String, String),
  home: String,
  scope: #(storage.Storage, String),
) -> Result(#(String, List(String)), String) {
  load_with(project, home, fn() {
    capability_preferences.load(settings.home(), Some(scope))
  })
}

/// `load_selected` with the capability preferences read by `preferences`,
/// which runs only when some file was discovered.
pub fn load_with(
  project: Result(String, String),
  home: String,
  preferences: fn() -> Result(capabilities.Preferences, String),
) -> Result(#(String, List(String)), String) {
  let #(project, skipped) = case project {
    Ok(dir) -> #(dir, [])
    Error(why) -> #("", ["project instruction files skipped: " <> why])
  }
  use files <- result.try(discover_instructions(project, home))
  case files {
    // An empty selection must not read or validate capability preferences.
    [] -> Ok(#("", skipped))
    _ -> {
      use preferences <- result.try(preferences())
      use selected <- result.try(select(ordered(files), preferences))
      use #(loaded, warnings) <- result.try(read(selected, Instructions))
      Ok(#(render(loaded), list.append(skipped, warnings)))
    }
  }
}

fn ordered(files: List(Candidate)) -> List(Candidate) {
  // Native discovery sorts within each directory; policy orders the locations.
  list.flat_map(
    [
      ProjectRoot,
      ProjectAgents,
      ProjectAlbedo,
      GlobalAgents,
      GlobalAlbedo,
      Builtin,
    ],
    fn(location) {
      list.filter(files, fn(file) {
        let Candidate(candidate_location, _, _) = file
        candidate_location == location
      })
    },
  )
}

fn scope(location: Location) -> String {
  case location {
    ProjectRoot | ProjectAgents | ProjectAlbedo -> "project"
    GlobalAgents | GlobalAlbedo | Builtin -> "global"
  }
}

fn select(
  files: List(Candidate),
  preferences: capabilities.Preferences,
) -> Result(List(Candidate), String) {
  use choices <- result.try(
    list.try_map(files, fn(file) {
      capabilities.enabled(
        preferences,
        capabilities.Instructions,
        scope(file.location) <> ":" <> file.display,
      )
      |> result.map(fn(enabled) { #(file, enabled) })
    }),
  )
  choices
  |> list.filter(fn(choice) { choice.1 })
  |> list.map(fn(choice) { choice.0 })
  |> Ok
}

fn render(loaded: List(#(Candidate, String))) -> String {
  case loaded {
    [] -> ""
    _ -> {
      let project =
        list.filter(loaded, fn(file) { scope(file.0.location) == "project" })
      let global =
        list.filter(loaded, fn(file) { scope(file.0.location) == "global" })
      "# Autoloaded instructions\n\n"
      <> "Project-level files define conventions for this project. Global-level files "
      <> "describe the user's general preferences. Apply both; when they conflict on "
      <> "project-specific work, follow the project-level convention. Files at the same "
      <> "level are concatenated rather than overriding one another.\n"
      <> render_group(
        "\n## Project-level conventions\n\nUse these for project-level conventions.\n",
        project,
      )
      <> render_group(
        "\n## Global user preferences\n\nUse these for acting in the user's preferences.\n",
        global,
      )
    }
  }
}

fn render_group(header: String, files: List(#(Candidate, String))) -> String {
  case files {
    [] -> ""
    _ ->
      header
      <> string.concat(
        list.map(files, fn(file) {
          "\n### " <> file.0.display <> "\n\n" <> file.1 <> "\n"
        }),
      )
  }
}

/// Instruction files above this size are skipped with a warning.
const max_file_bytes = 1_048_576

/// More files than this in one discovery is an error.
const max_files = 128

fn discover_instructions(
  workspace: String,
  home: String,
) -> Result(List(Candidate), String) {
  albedo_protect.attempt(fn() {
    discover_checked(workspace, home, instruction_name, markdown, "instruction")
    |> result.map(list.append(_, builtin_files()))
  })
  |> result.replace_error("instruction file discovery failed")
  |> result.flatten
}

/// The files named `name`, compared without case, in every location.
fn discover_named(
  workspace: String,
  home: String,
  name: String,
) -> Result(List(Candidate), String) {
  albedo_protect.attempt(fn() {
    let lower = string.lowercase(name)
    let matches = fn(entry) { string.lowercase(entry) == lower }
    discover_checked(workspace, home, matches, matches, "prompt")
  })
  |> result.replace_error("prompt file discovery failed")
  |> result.flatten
}

fn discover_checked(
  workspace: String,
  home: String,
  root_match: fn(String) -> Bool,
  directory_match: fn(String) -> Bool,
  kind: String,
) -> Result(List(Candidate), String) {
  let files = discover(workspace, home, root_match, directory_match)
  case list.length(files) <= max_files {
    True -> Ok(files)
    False ->
      Error(
        "more than "
        <> int.to_string(max_files)
        <> " "
        <> kind
        <> " files were discovered",
      )
  }
}

/// An empty workspace has no project files here: it is on another host. An
/// empty home has no global files.
fn discover(
  workspace: String,
  home: String,
  root_match: fn(String) -> Bool,
  directory_match: fn(String) -> Bool,
) -> List(Candidate) {
  let project = case workspace {
    "" -> []
    _ ->
      list.flatten([
        listed(ProjectRoot, workspace, fn(entry) { entry }, root_match),
        directory_files(ProjectAgents, workspace, ".agents", directory_match),
        directory_files(ProjectAlbedo, workspace, ".albedo", directory_match),
      ])
  }
  let global = case home {
    "" -> []
    _ ->
      list.append(
        directory_files(GlobalAgents, home, ".agents", directory_match),
        directory_files(GlobalAlbedo, home, ".albedo", directory_match),
      )
  }
  list.append(project, global)
}

/// Instructions shipped with albedo live in priv/instructions and rank last.
fn builtin_files() -> List(Candidate) {
  case priv.shipped("instructions") {
    Some(directory) ->
      listed(
        Builtin,
        directory,
        fn(entry) { join(["albedo", entry]) },
        markdown,
      )
    None -> []
  }
}

fn instruction_name(name: String) -> Bool {
  let lower = string.lowercase(name)
  lower == "agents.md" || lower == "claude.md"
}

fn markdown(name: String) -> Bool {
  let lower = string.lowercase(name)
  string.lowercase(extension(name)) == ".md"
  && lower != "system.md"
  && lower != "append_system.md"
}

fn directory_files(
  location: Location,
  base: String,
  directory: String,
  keep: fn(String) -> Bool,
) -> List(Candidate) {
  let display = case location {
    GlobalAgents | GlobalAlbedo -> fn(entry) { join(["~", directory, entry]) }
    _ -> fn(entry) { join([directory, entry]) }
  }
  listed(location, join([base, directory]), display, keep)
}

/// The sorted regular files of one directory that `keep` accepts, tagged
/// with their location and shown under their `display` names.
fn listed(
  location: Location,
  root: String,
  display: fn(String) -> String,
  keep: fn(String) -> Bool,
) -> List(Candidate) {
  case file_info.list(root) {
    Ok(entries) ->
      entries
      |> list.sort(string.compare)
      |> list.filter_map(fn(entry) {
        let path = join([root, entry])
        case keep(entry) && albedo_file.is_regular(path) {
          True -> Ok(Candidate(location, display(entry), path))
          False -> Error(Nil)
        }
      })
    Error(_) -> []
  }
}

/// Why a discovered file was not loaded.
type Unread {
  /// Too large: a warning, and the other files still load.
  Skipped(message: String)
  /// Unreadable or not text: the whole read fails.
  Failed(message: String)
}

/// Read every file, oldest to newest priority. Ordinary instruction files
/// keep their 1 MiB limit; named prompt files have none.
fn read(
  files: List(Candidate),
  limit: ReadLimit,
) -> Result(#(List(#(Candidate, String)), List(String)), String) {
  let #(max_bytes, kind) = case limit {
    Instructions -> #(Some(max_file_bytes), "instruction")
    Prompts -> #(None, "prompt")
  }
  albedo_protect.attempt(fn() { read_all(files, max_bytes, [], []) })
  |> result.replace_error(kind <> " file discovery failed")
  |> result.flatten
}

fn read_all(
  files: List(Candidate),
  limit: Option(Int),
  loaded: List(#(Candidate, String)),
  warnings: List(String),
) -> Result(#(List(#(Candidate, String)), List(String)), String) {
  case files {
    [] -> Ok(#(list.reverse(loaded), list.reverse(warnings)))
    [file, ..rest] ->
      case read_text(file, limit) {
        Ok(text) -> read_all(rest, limit, [#(file, text), ..loaded], warnings)
        Error(Skipped(warning)) ->
          read_all(rest, limit, loaded, [warning, ..warnings])
        Error(Failed(message)) -> Error(message)
      }
  }
}

fn read_text(file: Candidate, limit: Option(Int)) -> Result(String, Unread) {
  let oversized = Skipped(file.display <> " exceeds 1 MiB and was not loaded")
  let failed = fn(message) { Failed(file.display <> " " <> message) }
  case file_info.read(file.path) {
    Ok(file_info.Info(kind: file_info.Regular, size:, ..)) ->
      case limit {
        Some(limit) if size > limit -> Error(oversized)
        _ ->
          case read_contents(file.path, limit) {
            Error(Nil) -> Error(failed("cannot be read"))
            Ok(contents) -> {
              let size = bit_array.byte_size(contents)
              case limit {
                Some(limit) if limit < size -> Error(oversized)
                _ ->
                  bit_array.to_string(contents)
                  |> result.replace_error(failed("must be UTF-8 text"))
              }
            }
          }
      }
    _ -> Error(failed("is no longer a regular file"))
  }
}

/// The whole file, or at most one byte past `limit` so growth shows.
fn read_contents(path: String, limit: Option(Int)) -> Result(BitArray, Nil) {
  case limit {
    None -> albedo_file.read(path)
    Some(limit) ->
      albedo_file.read_prefix(path, limit + 1) |> result.replace_error(Nil)
  }
}

@external(erlang, "filename", "join")
fn join(parts: List(String)) -> String

@external(erlang, "filename", "absname")
fn absname(path: String) -> String

@external(erlang, "filename", "extension")
fn extension(name: String) -> String
