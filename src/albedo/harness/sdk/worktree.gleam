//// Worktrees: isolated version-control checkouts a session or agent works
//// in. This module is the contract between the host's worktree service and
//// the extensions around it: the provider a version-control extension
//// contributes (`extension.WorktreePlugin`), the `Worktree` record, the
//// `worktrees` capability through which extensions create, find and remove
//// worktrees, the `Origins` reads that linked workspace groups take, and
//// path, file and command helpers for providers.
////
//// The host owns the rest (core's `harness/worktree`): the `worktrees`
//// table, where checkouts go under albedo's home, naming, which provider
//// claims a directory, and which session occupies a worktree. It hands
//// each provider callback the runner it runs commands through.

import albedo/harness/sdk/local_command
import albedo/harness/sdk/location
import albedo/harness/sdk/storage
import albedo_bytes/scalars
import albedo_file
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/charlist.{type Charlist}
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

/// A repository a provider claims for a directory.
pub type Repo {
  Repo(
    kind: String,
    /// main checkout, never a secondary worktree dir.
    root: String,
    checkout: String,
    subdir: String,
  )
}

/// A worktree as the version-control tool lists it.
pub type VcsEntry {
  VcsEntry(
    name: String,
    /// git records the path, jj leaves it None.
    path: Option(String),
    revision: Option(String),
    branch: Option(String),
  )
}

/// What a provider creates: a checkout at `path` named `name`.
pub type CreateSpec {
  CreateSpec(
    path: String,
    name: String,
    revision: Option(String),
    branch: Option(String),
  )
}

/// A version-control extension's worktrees. The host calls each callback
/// with the runner the provider runs its commands through.
pub type Provider {
  Provider(
    kind: String,
    detect: fn(local_command.Runner, String) -> Option(Repo),
    create: fn(local_command.Runner, Repo, CreateSpec) ->
      Result(#(Option(String), Option(String)), String),
    list: fn(local_command.Runner, Repo) -> Result(List(VcsEntry), String),
    remove: fn(local_command.Runner, Repo, String, String, Bool) ->
      Result(Nil, String),
  )
}

pub type Worktree {
  Worktree(
    id: String,
    name: String,
    path: String,
    workspace: String,
    repo: String,
    origin: String,
    kind: String,
    revision: Option(String),
    branch: Option(String),
    session: Option(String),
    exists: Bool,
  )
}

/// A worktree to create: of the repository enclosing `origin`, with an
/// optional name, revision, branch, and provider `kind` (`git`, `jj`, ...;
/// any enabled provider when `None`), recorded as made by `created_by`.
pub type Request {
  Request(
    origin: String,
    name: Option(String),
    revision: Option(String),
    branch: Option(String),
    kind: Option(String),
    created_by: Option(String),
  )
}

/// The `worktrees` capability: the host's worktree service over the
/// session's enabled providers. Every function takes the calling
/// extension's storage handle. A worktree names the session that works in
/// it, so the reads that answer one, or a session found in one, need
/// `Sessions` as well, as `capability.functions` lists them.
pub type Worktrees {
  Worktrees(
    /// A new worktree under albedo's home, recorded with the directory it
    /// was made from as its origin.
    create: fn(storage.Storage, Request) -> Result(Worktree, String),
    /// A new worktree for an agent of this name, which the session (the
    /// last argument) makes, from the directory (the second argument). A
    /// taken name gets a suffix.
    create_for_agent: fn(storage.Storage, String, String, String) ->
      Result(Worktree, String),
    /// Record that a session (the last argument) works in the worktree
    /// whose id is the second argument.
    attach_session: fn(storage.Storage, String, String) -> Result(Nil, String),
    /// The worktree an id, name, path, or workspace names, looked up from
    /// the directory (the second argument).
    get: fn(storage.Storage, String, String) -> Result(Worktree, String),
    /// The worktree a session (the second argument) works in, recorded or
    /// containing its workspace (the third). `None` too when the caller does
    /// not declare `Sessions`.
    for_session: fn(storage.Storage, String, String) -> Option(Worktree),
    /// The worktrees of the repository enclosing the directory (the second
    /// argument), or of a repository path given as the third, or of every
    /// repository when the last is `True`.
    list: fn(storage.Storage, String, Option(String), Bool) ->
      Result(List(Worktree), String),
    /// Remove the worktree a target names, looked up from the directory
    /// (the second argument): its checkout, then its record, in the
    /// transaction where every declared extension follows the removal
    /// (`follow.WorktreeRemoved`). It refuses while a session in it is
    /// running unless `force` (the last argument).
    remove: fn(storage.Storage, String, String, Bool) -> Result(Bool, String),
    /// The session running in a worktree, if any. `None` too when the
    /// caller does not declare `Sessions`.
    running_occupant: fn(storage.Storage, Worktree) -> Option(String),
  )
}

/// The host's reads of its worktree records that a linked workspace group
/// takes (`sdk/links`), on the caller's connection. Neither answers a
/// session, so any extension reads them.
pub type Origins {
  Origins(
    /// The workspace the worktree containing a workspace was made from, or
    /// the workspace itself when no worktree contains it.
    origin: fn(sqlight.Connection, String) -> String,
    /// The workspaces of the worktrees made from an origin, oldest first.
    made_from: fn(sqlight.Connection, String) -> List(String),
  )
}

/// Origins for a workspace that no worktree contains: the workspace is its
/// own origin and nothing was made from it.
pub fn no_origins() -> Origins {
  Origins(origin: fn(_, workspace) { workspace }, made_from: fn(_, _) { [] })
}

pub fn to_json(wt: Worktree) -> Json {
  json.object([
    #("id", json.string(wt.id)),
    #("name", json.string(wt.name)),
    #("path", json.string(wt.path)),
    #("workspace", json.string(wt.workspace)),
    #("repo", json.string(wt.repo)),
    #("origin", json.string(wt.origin)),
    #("kind", json.string(wt.kind)),
    #("revision", json.nullable(wt.revision, json.string)),
    #("branch", json.nullable(wt.branch, json.string)),
    #("session", json.nullable(wt.session, json.string)),
    #("exists", json.bool(wt.exists)),
  ])
}

pub fn join_path(base: String, child: String) -> String {
  case base, child {
    _, "" -> base
    "/", _ -> "/" <> string.trim_start(child)
    _, _ -> string.trim_end(base) <> "/" <> child
  }
}

/// `dir` relative to `checkout_root`, or `""` when it is the root or
/// outside it. Both are normalized lexically.
pub fn relative_subdir(checkout_root: String, dir: String) -> String {
  let root = location.normalise_absolute_path(checkout_root)
  let target = location.normalise_absolute_path(dir)
  case target == root {
    True -> ""
    False ->
      case root {
        "/" -> scalars.drop(target, 1)
        _ ->
          case string.starts_with(target, root <> "/") {
            True -> scalars.drop(target, scalars.length(root) + 1)
            False -> ""
          }
      }
  }
}

pub fn parent_dir(dir: String) -> Option(String) {
  case dir, list.reverse(string.split(dir, "/")) {
    "/", _ -> None
    _, [_, ""] -> Some("/")
    _, [_, ..rest] -> Some(rest |> list.reverse |> string.join("/"))
    _, [] -> None
  }
}

/// The nearest directory from `dir` up whose marker exists.
pub fn find_checkout(
  dir: String,
  marker_exists: fn(String) -> Bool,
) -> Option(String) {
  case marker_exists(dir), parent_dir(dir) {
    True, _ -> Some(dir)
    False, Some(parent) -> find_checkout(parent, marker_exists)
    False, None -> None
  }
}

pub fn present(value: Option(String)) -> Option(String) {
  case option.map(value, string.trim) {
    Some("") -> None
    other -> other
  }
}

pub fn strip_suffix(text: String, suffix: String) -> Option(String) {
  case string.ends_with(text, suffix) {
    True ->
      Some(scalars.take(text, scalars.length(text) - scalars.length(suffix)))
    False -> None
  }
}

/// Commands run here may print a lot. Output past this many bytes is dropped.
const output_cap = 1_048_576

/// Stdout and stderr of `program`, run through `run`, once it exits 0
/// within `timeout_ms`, else why not: its trimmed output, or its exit status
/// when it printed nothing.
pub fn exec(
  run: local_command.Runner,
  program: String,
  args: List(String),
  cwd: String,
  timeout_ms: Int,
) -> Result(String, String) {
  case
    run(local_command.Command(
      program:,
      args:,
      cwd:,
      timeout_ms:,
      merge_stderr: True,
      cap: output_cap,
    ))
  {
    Error(Nil) -> Error(program <> " is not installed or not on PATH")
    Ok(local_command.Exited(0, output)) -> Ok(output)
    Ok(local_command.Exited(status, output)) ->
      case string.trim(output) {
        "" -> Error("exited with status " <> int.to_string(status))
        trimmed -> Error(trimmed)
      }
    Ok(local_command.TimedOut) -> Error("command timed out")
    Ok(local_command.Failed(reason)) -> Error(reason)
  }
}

@external(erlang, "filelib", "is_dir")
pub fn is_dir(path: String) -> Bool

@external(erlang, "filelib", "is_regular")
pub fn is_file(path: String) -> Bool

/// A file's contents when it reads and is UTF-8 text.
pub fn read_file(path: String) -> Result(String, Nil) {
  use bytes <- result.try(albedo_file.read(path))
  bit_array.to_string(bytes)
}

/// Create `dir` and every missing parent.
pub fn ensure_dir(dir: String) -> Result(Nil, String) {
  file_result(ensure_parent(filename_join(dir, "x")))
  |> result.map_error(format_error)
}

/// Delete `dir` and everything under it. Nothing there already is success.
pub fn delete_tree(dir: String) -> Result(Nil, String) {
  case exists(dir) {
    False -> Ok(Nil)
    True ->
      case file_result(del_dir_r(dir)) {
        Ok(Nil) -> Ok(Nil)
        Error(reason) ->
          case reason == atom.to_dynamic(atom.create("enoent")) {
            True -> Ok(Nil)
            False -> Error(format_error(reason))
          }
      }
  }
}

/// OTP's `ok`, or the reason of its `{error, Reason}`.
fn file_result(answer: Dynamic) -> Result(Nil, Dynamic) {
  case answer == atom.to_dynamic(atom.create("ok")) {
    True -> Ok(Nil)
    False -> Error(element(2, answer))
  }
}

fn format_error(reason: Dynamic) -> String {
  charlist.to_string(file_format_error(reason))
}

@external(erlang, "erlang", "element")
fn element(index: Int, tuple: Dynamic) -> Dynamic

@external(erlang, "filename", "join")
fn filename_join(directory: String, name: String) -> String

@external(erlang, "filelib", "ensure_dir")
fn ensure_parent(path: String) -> Dynamic

/// A file or directory.
@external(erlang, "filelib", "is_file")
fn exists(path: String) -> Bool

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

@external(erlang, "file", "format_error")
fn file_format_error(reason: Dynamic) -> Charlist
