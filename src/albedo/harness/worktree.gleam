import albedo/daemon/bus
import albedo/harness/local_command
import albedo/harness/location
import albedo/harness/sdk/digest
import albedo/harness/sdk/file
import albedo/harness/sdk/follow
import albedo/harness/sdk/settings
import albedo/harness/sdk/storage
import albedo/harness/sdk/store
import albedo/text_scalars
import albedo_clock
import gleam/bit_array
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist.{type Charlist}
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

pub type Repo {
  Repo(
    kind: String,
    /// main checkout, never a secondary worktree dir.
    root: String,
    checkout: String,
    subdir: String,
  )
}

pub type VcsEntry {
  VcsEntry(
    name: String,
    /// git records the path, jj leaves it None.
    path: Option(String),
    revision: Option(String),
    branch: Option(String),
  )
}

pub type CreateSpec {
  CreateSpec(
    path: String,
    name: String,
    revision: Option(String),
    branch: Option(String),
  )
}

pub type Provider {
  Provider(
    kind: String,
    detect: fn(String) -> Option(Repo),
    create: fn(Repo, CreateSpec) ->
      Result(#(Option(String), Option(String)), String),
    list: fn(Repo) -> Result(List(VcsEntry), String),
    remove: fn(Repo, String, String, Bool) -> Result(Nil, String),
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

const schema =
  "CREATE TABLE IF NOT EXISTS worktrees (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    path TEXT NOT NULL,
    workspace TEXT NOT NULL,
    repo TEXT NOT NULL,
    origin TEXT NOT NULL,
    kind TEXT NOT NULL,
    revision TEXT,
    branch TEXT,
    session TEXT,
    created_by TEXT,
    created_at INTEGER NOT NULL
  ) WITHOUT ROWID;"

pub fn apply(db: sqlight.Connection) -> Result(Nil, String) {
  store.exec(db, schema)
}

pub fn initialise(ledger: storage.Storage) -> Result(Nil, String) {
  storage.query(ledger, apply)
}

pub fn forget_session(
  db: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  store.run(db, "UPDATE worktrees SET session=NULL WHERE session=?", [
    sqlight.text(session),
  ])
}

const allowed_chars =
  "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_"

pub fn valid_name(name: String) -> Result(String, String) {
  let trimmed = string.trim(name)
  let allowed = string.to_graphemes(allowed_chars)
  let length = text_scalars.length(trimmed)
  case
    trimmed != ""
    && length <= 48
    && !string.starts_with(trimmed, "-")
    && !string.starts_with(trimmed, ".")
    && list.all(string.to_graphemes(trimmed), list.contains(allowed, _))
  {
    True -> Ok(trimmed)
    False ->
      Error(
        "worktree name must be 1-48 characters of a-z, A-Z, 0-9, '-' or '_'",
      )
  }
}

pub fn repo_slug(repo_root: String) -> String {
  let normalized = location.normalise_absolute_path(repo_root)
  let base =
    string.split(normalized, "/")
    |> list.filter(fn(part) { part != "" })
    |> list.last
    |> result.unwrap("repo")
    |> sanitize_slug
  let hash = text_scalars.take(sha256_hex(normalized), 8)
  base <> "-" <> hash
}

pub fn sanitize_slug(text: String) -> String {
  let allowed = string.to_graphemes(allowed_chars)
  let cleaned =
    string.to_graphemes(text)
    |> list.map(fn(ch) {
      case list.contains(allowed, ch) {
        True -> ch
        False -> "-"
      }
    })
    |> string.concat
    |> trim_dashes
    |> text_scalars.take(24)
    |> trim_dashes
  case cleaned {
    "" -> "repo"
    _ -> cleaned
  }
}

fn trim_dashes(text: String) -> String {
  let is_dash = fn(ch) { ch == "-" }
  string.to_graphemes(text)
  |> list.drop_while(is_dash)
  |> list.reverse
  |> list.drop_while(is_dash)
  |> list.reverse
  |> string.concat
}

pub fn base_dir() -> String {
  join_path(settings.home(), "wt")
}

pub fn worktree_path(repo_root: String, name: String) -> String {
  join_path(join_path(base_dir(), repo_slug(repo_root)), name)
}

pub fn worktree_id(repo_root: String, name: String) -> String {
  repo_slug(repo_root) <> "/" <> name
}

pub fn detect(
  providers: List(Provider),
  dir: String,
) -> Result(#(Provider, Repo), String) {
  let normalized = location.normalise_absolute_path(dir)
  list.find_map(providers, fn(provider) {
    case provider.detect(normalized) {
      Some(repo) -> Ok(#(provider, repo))
      None -> Error(Nil)
    }
  })
  |> result.replace_error(
    "no enabled worktree provider (jj, git, ...) matched " <> dir,
  )
}

pub fn create(
  ledger: storage.Storage,
  providers: List(Provider),
  origin_cwd: String,
  name: Option(String),
  revision: Option(String),
  branch: Option(String),
  created_by: Option(String),
  session: Option(String),
) -> Result(Worktree, String) {
  use _ <- result.try(initialise(ledger))
  use _ <- result.try(case location.parse(origin_cwd) {
    Ok(location.Local(_)) -> Ok(Nil)
    Ok(location.Remote(..)) ->
      Error("worktrees on remote ssh locations are not supported yet")
    Error(reason) -> Error(reason)
  })
  let origin_dir = location.normalise_absolute_path(origin_cwd)
  use #(provider, repo) <- result.try(detect(providers, origin_dir))
  let canonical_origin = resolve_origin(ledger, origin_dir)
  use chosen_name <- result.try(choose_name(ledger, repo.root, name))
  let path = worktree_path(repo.root, chosen_name)
  let id = worktree_id(repo.root, chosen_name)
  let workspace = case repo.subdir {
    "" -> path
    sub -> join_path(path, sub)
  }
  use _ <- result.try(ensure_dir(join_path(base_dir(), repo_slug(repo.root))))
  let spec =
    CreateSpec(
      path: path,
      name: chosen_name,
      revision: revision,
      branch: branch,
    )
  use #(resolved_rev, resolved_branch) <- result.try(provider.create(repo, spec))
  let wt =
    Worktree(
      id: id,
      name: chosen_name,
      path: path,
      workspace: workspace,
      repo: repo.root,
      origin: canonical_origin,
      kind: provider.kind,
      revision: option.or(resolved_rev, revision),
      branch: option.or(resolved_branch, branch),
      session: session,
      exists: is_dir(path),
    )
  case record(ledger, wt, created_by) {
    Ok(Nil) -> Ok(wt)
    Error(err) -> {
      let _ = provider.remove(repo, chosen_name, path, True)
      let _ = delete_tree(path)
      Error(err)
    }
  }
}

pub fn create_for_agent(
  ledger: storage.Storage,
  providers: List(Provider),
  origin_cwd: String,
  agent_name: String,
  created_by: String,
) -> Result(Worktree, String) {
  use _ <- result.try(initialise(ledger))
  let origin_dir = location.normalise_absolute_path(origin_cwd)
  use #(_, repo) <- result.try(detect(providers, origin_dir))
  let base_name = sanitize_slug(string.lowercase(string.trim(agent_name)))
  let chosen = case choose_name(ledger, repo.root, Some(base_name)) {
    Ok(free) -> free
    Error(_) ->
      base_name
      <> "-"
      <> text_scalars.take(
        sha256_hex(base_name <> ":" <> int.to_string(albedo_clock.system_ms())),
        6,
      )
  }
  create(
    ledger,
    providers,
    origin_cwd,
    Some(chosen),
    None,
    None,
    Some(created_by),
    None,
  )
}

pub fn attach_session(
  ledger: storage.Storage,
  id: String,
  session: String,
) -> Result(Nil, String) {
  storage.write(ledger, "UPDATE worktrees SET session=? WHERE id=?", [
    sqlight.text(session),
    sqlight.text(id),
  ])
}

/// This module's path, as `capability.functions` names it. A `Worktree`
/// names the session that works in it, so every function that answers one
/// the caller did not create, or a session found in one, is gated under
/// `Sessions`.
const module = "albedo/harness/worktree"

pub fn get(
  ledger: storage.Storage,
  providers: List(Provider),
  cwd: String,
  target: String,
) -> Result(Worktree, String) {
  use _ <- result.try(storage.permit(ledger, module, "get"))
  find(ledger, providers, cwd, target)
}

fn find(
  ledger: storage.Storage,
  providers: List(Provider),
  cwd: String,
  target: String,
) -> Result(Worktree, String) {
  use _ <- result.try(initialise(ledger))
  let key = string.trim(target)
  use <- bool.guard(key == "", Error("worktree identifier is empty"))
  let repo_root = case detect(providers, cwd) {
    Ok(#(_, repo)) -> Some(repo.root)
    Error(_) -> None
  }
  case find_recorded(ledger, key, repo_root) {
    Ok(Some(wt)) -> Ok(refresh_one(providers, wt))
    Ok(None) -> {
      use <- bool.guard(
        option.is_none(repo_root),
        Error("worktree not found: " <> key),
      )
      use all <- result.try(list_for_repo(ledger, providers, cwd))
      list.find(all, fn(wt) {
        wt.id == key || wt.name == key || wt.path == key || wt.workspace == key
      })
      |> result.replace_error("worktree not found: " <> key)
    }
    Error(err) -> Error(err)
  }
}

pub fn for_session(
  ledger: storage.Storage,
  session: String,
  cwd: String,
) -> Option(Worktree) {
  use <- denied_none(ledger, "for_session")
  let at = normalise(cwd)
  first_row(
    ledger,
    "WHERE session=? OR workspace=? OR path=? OR instr(?, path || '/') = 1 ORDER BY session=? DESC",
    [
      sqlight.text(session),
      sqlight.text(at),
      sqlight.text(at),
      sqlight.text(at),
      sqlight.text(session),
    ],
  )
  |> result.unwrap(None)
}

pub fn for_workspace(
  ledger: storage.Storage,
  workspace: String,
) -> Option(Worktree) {
  use <- denied_none(ledger, "for_workspace")
  in_workspace(ledger, workspace)
}

/// `for_workspace` without the capability check, for `create`, which reads
/// only the recorded origin.
fn in_workspace(
  ledger: storage.Storage,
  workspace: String,
) -> Option(Worktree) {
  let at = normalise(workspace)
  first_row(ledger, "WHERE workspace=? OR path=? OR instr(?, path || '/') = 1", [
    sqlight.text(at),
    sqlight.text(at),
    sqlight.text(at),
  ])
  |> result.unwrap(None)
}

pub fn list(
  ledger: storage.Storage,
  providers: List(Provider),
  cwd: String,
  repo_filter: Option(String),
  all_repos: Bool,
) -> Result(List(Worktree), String) {
  use _ <- result.try(storage.permit(ledger, module, "list"))
  use _ <- result.try(initialise(ledger))
  case all_repos, repo_filter {
    True, _ -> list_all_recorded(ledger, providers)
    False, Some(given) if given != "" -> list_for_repo(ledger, providers, given)
    False, _ ->
      case detect(providers, cwd) {
        Ok(_) -> list_for_repo(ledger, providers, cwd)
        Error(_) -> list_all_recorded(ledger, providers)
      }
  }
}

/// Every declared extension's `follow.WorktreeRemoved` runs in the transaction
/// that deletes the worktree's record, after its checkout is gone.
pub fn remove(
  ledger: storage.Storage,
  providers: List(Provider),
  followers: List(follow.Follower),
  cwd: String,
  target: String,
  force: Bool,
) -> Result(Bool, String) {
  use _ <- result.try(storage.permit(ledger, module, "remove"))
  use wt <- result.try(find(ledger, providers, cwd, target))
  use <- bool.guard(
    !string.starts_with(wt.path, base_dir() <> "/"),
    Error(
      "cannot remove external worktree outside "
      <> base_dir()
      <> ": "
      <> wt.path,
    ),
  )
  use _ <- result.try(case force, occupant(ledger, wt) {
    False, Some(active_session) ->
      Error(
        "worktree "
        <> wt.id
        <> " has a running session ("
        <> active_session
        <> "); stop or close the session first, or pass force=True",
      )
    _, _ -> Ok(Nil)
  })
  use <- bool.guard(
    wt.path == wt.repo,
    Error("cannot remove the main repository checkout: " <> wt.repo),
  )
  let on_disk = is_dir(wt.path)
  use _ <- result.try(case list.find(providers, fn(p) { p.kind == wt.kind }) {
    Ok(p) ->
      case
        p.remove(Repo(wt.kind, wt.repo, wt.repo, ""), wt.name, wt.path, force)
      {
        Error(err) if !force && on_disk -> Error(err)
        _ -> Ok(Nil)
      }
    Error(_) -> Ok(Nil)
  })
  // jj forget leaves the directory on disk.
  use _ <- result.try(delete_tree(wt.path))
  use _ <- result.try(
    storage.query(ledger, fn(db) {
      store.transaction(db, fn() {
        use _ <- result.try(follow.apply(
          followers,
          db,
          follow.WorktreeRemoved(wt.workspace, wt.path, wt.origin),
        ))
        store.run(db, "DELETE FROM worktrees WHERE id=?", [sqlight.text(wt.id)])
      })
    }),
  )
  Ok(True)
}

/// The session running in `wt`, if any. `None` too when the caller does not
/// declare `Sessions`.
pub fn running_occupant(
  ledger: storage.Storage,
  wt: Worktree,
) -> Option(String) {
  use <- denied_none(ledger, "running_occupant")
  occupant(ledger, wt)
}

/// `None` when `ledger` may not call `function`, whose answer is an
/// `Option` with no error to carry the refusal, and otherwise `answer()`.
/// `storage.permit` logs the refusal.
fn denied_none(
  ledger: storage.Storage,
  function: String,
  answer: fn() -> Option(a),
) -> Option(a) {
  case storage.permit(ledger, module, function) {
    Ok(Nil) -> answer()
    Error(_) -> None
  }
}

fn occupant(ledger: storage.Storage, wt: Worktree) -> Option(String) {
  sessions_in(ledger, wt)
  |> result.unwrap([])
  |> list.find(bus.is_running)
  |> option.from_result
}

fn sessions_in(
  ledger: storage.Storage,
  wt: Worktree,
) -> Result(List(String), String) {
  use ids <- result.map(storage.read(
    ledger,
    "SELECT id FROM sessions WHERE cwd=? OR cwd=? OR instr(cwd, ?) = 1 OR desired_workspace=? OR desired_workspace=? OR instr(desired_workspace, ?) = 1",
    [
      sqlight.text(wt.workspace),
      sqlight.text(wt.path),
      sqlight.text(wt.path <> "/"),
      sqlight.text(wt.workspace),
      sqlight.text(wt.path),
      sqlight.text(wt.path <> "/"),
    ],
    decode.field(0, decode.string, decode.success),
  ))
  case wt.session {
    Some(id) -> [id, ..ids]
    None -> ids
  }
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

const columns = "id,name,path,workspace,repo,origin,kind,revision,branch,session"

fn normalise(path: String) -> String {
  case path {
    "/" <> _ -> location.normalise_absolute_path(path)
    _ -> path
  }
}

fn query_rows(
  ledger: storage.Storage,
  clause: String,
  params: List(sqlight.Value),
) -> Result(List(Worktree), String) {
  storage.read(
    ledger,
    "SELECT " <> columns <> " FROM worktrees " <> clause,
    params,
    row_decoder(),
  )
}

fn first_row(
  ledger: storage.Storage,
  clause: String,
  params: List(sqlight.Value),
) -> Result(Option(Worktree), String) {
  query_rows(ledger, clause <> " LIMIT 1", params)
  |> result.map(fn(rows) { list.first(rows) |> option.from_result })
}

fn row_decoder() -> decode.Decoder(Worktree) {
  use id <- decode.field(0, decode.string)
  use name <- decode.field(1, decode.string)
  use path <- decode.field(2, decode.string)
  use workspace <- decode.field(3, decode.string)
  use repo <- decode.field(4, decode.string)
  use origin <- decode.field(5, decode.string)
  use kind <- decode.field(6, decode.string)
  use revision <- decode.field(7, decode.optional(decode.string))
  use branch <- decode.field(8, decode.optional(decode.string))
  use session <- decode.field(9, decode.optional(decode.string))
  decode.success(Worktree(
    id: id,
    name: name,
    path: path,
    workspace: workspace,
    repo: repo,
    origin: origin,
    kind: kind,
    revision: revision,
    branch: branch,
    session: session,
    exists: is_dir(path),
  ))
}

fn record(
  ledger: storage.Storage,
  wt: Worktree,
  created_by: Option(String),
) -> Result(Nil, String) {
  storage.write(
    ledger,
    "INSERT INTO worktrees(id,name,path,workspace,repo,origin,kind,revision,branch,session,created_by,created_at)
     VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
     ON CONFLICT(id) DO UPDATE SET
       path=excluded.path,
       workspace=excluded.workspace,
       origin=excluded.origin,
       kind=excluded.kind,
       revision=COALESCE(excluded.revision,worktrees.revision),
       branch=COALESCE(excluded.branch,worktrees.branch),
       session=COALESCE(excluded.session,worktrees.session)",
    [
      sqlight.text(wt.id),
      sqlight.text(wt.name),
      sqlight.text(wt.path),
      sqlight.text(wt.workspace),
      sqlight.text(wt.repo),
      sqlight.text(wt.origin),
      sqlight.text(wt.kind),
      sqlight.nullable(sqlight.text, wt.revision),
      sqlight.nullable(sqlight.text, wt.branch),
      sqlight.nullable(sqlight.text, wt.session),
      sqlight.nullable(sqlight.text, created_by),
      sqlight.int(albedo_clock.system_seconds()),
    ],
  )
}

fn resolve_origin(ledger: storage.Storage, origin_dir: String) -> String {
  case in_workspace(ledger, origin_dir) {
    Some(existing) -> existing.origin
    None -> origin_dir
  }
}

fn choose_name(
  ledger: storage.Storage,
  repo_root: String,
  given: Option(String),
) -> Result(String, String) {
  case given {
    Some(raw) if raw != "" -> {
      use validated <- result.try(valid_name(raw))
      let exists =
        Error("worktree '" <> validated <> "' already exists in " <> repo_root)
      use <- bool.guard(is_dir(worktree_path(repo_root, validated)), exists)
      case
        first_row(ledger, "WHERE repo=? AND name=?", [
          sqlight.text(repo_root),
          sqlight.text(validated),
        ])
      {
        Ok(None) -> Ok(validated)
        _ -> exists
      }
    }
    _ -> {
      Ok(
        "wt-"
        <> text_scalars.take(
          sha256_hex(
            repo_root <> ":" <> int.to_string(albedo_clock.system_ms()),
          ),
          8,
        ),
      )
    }
  }
}

fn find_recorded(
  ledger: storage.Storage,
  key: String,
  repo_root: Option(String),
) -> Result(Option(Worktree), String) {
  let at = normalise(key)
  let repo = sqlight.nullable(sqlight.text, repo_root)
  first_row(
    ledger,
    "WHERE id=? OR path=? OR workspace=? OR (name=? AND (? IS NULL OR repo=?)) ORDER BY id=? DESC, repo=? DESC",
    [
      sqlight.text(key),
      sqlight.text(at),
      sqlight.text(at),
      sqlight.text(key),
      repo,
      repo,
      sqlight.text(key),
      repo,
    ],
  )
}

fn list_for_repo(
  ledger: storage.Storage,
  providers: List(Provider),
  cwd: String,
) -> Result(List(Worktree), String) {
  use #(provider, repo) <- result.try(detect(providers, cwd))
  use recorded <- result.try(
    query_rows(ledger, "WHERE repo=? ORDER BY created_at DESC, name ASC", [
      sqlight.text(repo.root),
    ]),
  )
  let entries = provider.list(repo) |> result.unwrap([])
  let merged = list.map(recorded, merge_vcs(_, entries))
  let known = list.map(merged, fn(wt) { wt.name })
  let extra =
    list.filter_map(entries, fn(entry) {
      let path = option.unwrap(entry.path, worktree_path(repo.root, entry.name))
      use <- bool.guard(
        entry.name == "default"
          || entry.path == Some(repo.root)
          || list.contains(known, entry.name)
          || !is_dir(path),
        Error(Nil),
      )
      Ok(Worktree(
        id: worktree_id(repo.root, entry.name),
        name: entry.name,
        path: path,
        workspace: path,
        repo: repo.root,
        origin: repo.root,
        kind: provider.kind,
        revision: entry.revision,
        branch: entry.branch,
        session: None,
        exists: True,
      ))
    })
  Ok(list.append(merged, extra))
}

fn list_all_recorded(
  ledger: storage.Storage,
  providers: List(Provider),
) -> Result(List(Worktree), String) {
  use rows <- result.map(
    query_rows(ledger, "ORDER BY created_at DESC, name ASC", []),
  )
  list.map(rows, refresh_one(providers, _))
}

fn merge_vcs(wt: Worktree, entries: List(VcsEntry)) -> Worktree {
  case list.find(entries, fn(e) { e.name == wt.name }) {
    Ok(entry) ->
      Worktree(
        ..wt,
        revision: option.or(entry.revision, wt.revision),
        branch: option.or(entry.branch, wt.branch),
      )
    Error(_) -> wt
  }
}

fn refresh_one(providers: List(Provider), wt: Worktree) -> Worktree {
  case wt.exists, list.find(providers, fn(p) { p.kind == wt.kind }) {
    True, Ok(provider) ->
      provider.list(Repo(wt.kind, wt.repo, wt.repo, ""))
      |> result.unwrap([])
      |> merge_vcs(wt, _)
    _, _ -> wt
  }
}

pub fn join_path(base: String, child: String) -> String {
  case base, child {
    _, "" -> base
    "/", _ -> "/" <> string.trim_start(child)
    _, _ -> string.trim_end(base) <> "/" <> child
  }
}

pub fn relative_subdir(checkout_root: String, dir: String) -> String {
  let root = location.normalise_absolute_path(checkout_root)
  let target = location.normalise_absolute_path(dir)
  case target == root {
    True -> ""
    False ->
      case root {
        "/" -> text_scalars.drop(target, 1)
        _ ->
          case string.starts_with(target, root <> "/") {
            True -> text_scalars.drop(target, text_scalars.length(root) + 1)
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
      Some(text_scalars.take(
        text,
        text_scalars.length(text) - text_scalars.length(suffix),
      ))
    False -> None
  }
}

/// Commands run here may print a lot. Output past this many bytes is dropped.
const output_cap = 1_048_576

/// Stdout and stderr of `program` once it exits 0 within `timeout_ms`, else
/// why not: its trimmed output, or its exit status when it printed nothing.
pub fn exec(
  program: String,
  args: List(String),
  cwd: String,
  timeout_ms: Int,
) -> Result(String, String) {
  case
    local_command.run(
      program,
      args,
      cwd,
      timeout_ms,
      merge_stderr: True,
      cap: output_cap,
    )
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
  use bytes <- result.try(file.read(path))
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

/// Lowercase hex SHA-256 of `text`.
pub fn sha256_hex(text: String) -> String {
  digest.hex(digest.sha256(bit_array.from_string(text)))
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
