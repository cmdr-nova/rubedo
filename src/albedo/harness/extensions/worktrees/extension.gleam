import albedo/harness/extensions/worktrees/transfer
import albedo/harness/location
import albedo/harness/sdk/capability
import albedo/harness/sdk/extension
import albedo/harness/sdk/family
import albedo/harness/sdk/follow
import albedo/harness/sdk/host
import albedo/harness/sdk/rpc
import albedo/harness/sdk/storage
import albedo/harness/worktree
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

pub fn extension() -> extension.Extension {
  extension.Extension(
    "worktrees",
    "Create, inspect, query, and remove isolated version-control worktrees.",
    ["python"],
    [
      extension.TransferPlugin(transfer.adapter()),
      extension.ToolPlugin(instructions, [], ["worktrees"], [
        #("worktrees", fn(context: host.Context, method, args) {
          handle(
            context.storage,
            context.worktrees,
            context.followers,
            context.session,
            method,
            args,
          )
        }),
      ]),
      extension.ScopedManagedPlugin(fn(db, session, workspace) {
        Ok(case worktree.for_session(storage.ledger(db), session, workspace) {
          Some(wt) ->
            extension.Managed(..extension.empty(), context: context(wt))
          None -> extension.empty()
        })
      }),
      extension.CleanPlugin(worktree.forget_session),
    ],
    extension.storage_initialise(fn(scope) {
      worktree.initialise(storage.ledger(scope))
    }),
    tables: [],
    reads:,
    uses:,
  )
}

/// The core tables this extension's SQL reads: a session's workspace, and
/// the names of the sessions that own worktrees.
pub const reads = ["sessions", "session_family"]

const instructions =
  "await worktrees.create(name=None, revision=None, branch=None, kind=None, cwd=None) makes an isolated checkout of the repository enclosing cwd (default: your workspace) under ~/.albedo/wt/<repo-slug>/<name> with whichever version-control extension (jj, git, ...) owns the repository (kind=\"git\" or \"jj\" picks one when both do; jj wins by default), and returns a Worktree; without a name one is chosen. await worktrees.get(target, cwd=None) returns the Worktree for an id, name, or path (a Worktree is accepted too). await worktrees.list(query=\"\", repo=None, kind=None, session=None, all=False) returns a list of Worktrees and await worktrees.query(...) takes the same filters and returns a record with worktrees and count; query matches case-insensitively against id, name, path, workspace, repo, kind, revision, branch, and the owning session's name or id, `repo` is a repository path (or a substring of one), `kind` is \"jj\", \"git\", ..., `session` is \"self\", \"parent\", a name, a session id, or an agent handle and keeps the worktrees that session works in, and all=True looks across every repository instead of just yours. await worktrees.remove(target, force=False, cwd=None) deletes a worktree and returns True; it refuses while a session in it is mid-turn unless force=True. A Worktree has id, name, path, workspace (the directory inside it that matches your subdirectory), repo, origin, kind, revision, branch, session, exists, and await wt.remove(force=False). Pass one to agents.self.spawn(..., worktree=wt) or agents.start(..., worktree=wt), or worktree=True to make a fresh one for the agent, and its kernel runs there; worktrees are never deleted automatically, closing the agent keeps them, so remove them yourself when merged or abandoned. WorktreeError is raised when a call fails, such as when no enabled extension recognises the repository."

fn context(wt: worktree.Worktree) -> String {
  "This workspace is "
  <> wt.kind
  <> " worktree \""
  <> wt.name
  <> "\" ("
  <> wt.path
  <> ") of "
  <> wt.origin
  <> ". memory and the work ledger are shared with "
  <> wt.origin
  <> "."
}

fn handle(
  db: storage.Storage,
  providers: List(worktree.Provider),
  followers: List(follow.Follower),
  session: String,
  method: String,
  args: decode.Dynamic,
) -> Result(json.Json, #(String, String)) {
  rpc.serve(
    method,
    args,
    fn(method, args) {
      dispatch(db, providers, followers, session, method, args)
    },
    fn(message) { #("worktree", message) },
  )
}

fn dispatch(
  db: storage.Storage,
  providers: List(worktree.Provider),
  followers: List(follow.Follower),
  session: String,
  method: String,
  args: decode.Dynamic,
) -> Result(json.Json, String) {
  case method {
    "worktrees.create" -> {
      use #(name, revision, branch, kind, cwd) <- result.try(rpc.args(
        args,
        {
          use name <- optional("name", decode.string)
          use revision <- optional("revision", decode.string)
          use branch <- optional("branch", decode.string)
          use kind <- optional("kind", decode.string)
          use cwd <- optional("cwd", decode.string)
          decode.success(#(name, revision, branch, kind, cwd))
        },
        "worktrees.create takes optional name, revision, branch, kind, and cwd strings",
      ))
      use origin <- result.try(effective_cwd(db, session, cwd))
      use chosen <- result.try(select_providers(providers, kind))
      worktree.create(
        storage.ledger(db),
        chosen,
        origin,
        name,
        revision,
        branch,
        Some(session),
        None,
      )
      |> result.map(worktree.to_json)
    }
    "worktrees.get" -> {
      use #(target, cwd) <- result.try(rpc.args(
        args,
        {
          use target <- decode.field("target", decode.string)
          use cwd <- optional("cwd", decode.string)
          decode.success(#(target, cwd))
        },
        "worktrees.get takes a target string and an optional cwd",
      ))
      use origin <- result.try(effective_cwd(db, session, cwd))
      worktree.get(storage.ledger(db), providers, origin, target)
      |> result.map(worktree.to_json)
    }
    "worktrees.list" -> {
      use #(cwd, repo, all, to) <- result.try(rpc.args(
        args,
        {
          use cwd <- optional("cwd", decode.string)
          use repo <- optional("repo", decode.string)
          use all <- decode.optional_field("all", False, decode.bool)
          use to <- optional("to", decode.string)
          decode.success(#(cwd, repo, all, to))
        },
        "worktrees.list takes optional cwd, repo, all, and to",
      ))
      use origin <- result.try(effective_cwd(db, session, cwd))
      use found <- result.try(worktree.list(
        storage.ledger(db),
        providers,
        origin,
        repo,
        all,
      ))
      use kept <- result.map(of_session(db, session, to, found))
      listed(db, kept)
    }
    "worktrees.remove" -> {
      use #(target, force, cwd) <- result.try(rpc.args(
        args,
        {
          use target <- decode.field("target", decode.string)
          use force <- decode.optional_field("force", False, decode.bool)
          use cwd <- optional("cwd", decode.string)
          decode.success(#(target, force, cwd))
        },
        "worktrees.remove takes a target string, an optional force bool, and an optional cwd",
      ))
      use origin <- result.try(effective_cwd(db, session, cwd))
      worktree.remove(
        storage.ledger(db),
        providers,
        followers,
        origin,
        target,
        force,
      )
      |> result.map(json.bool)
    }
    _ -> Error("unknown host operation")
  }
}

fn select_providers(
  providers: List(worktree.Provider),
  kind: Option(String),
) -> Result(List(worktree.Provider), String) {
  case kind |> option.map(string.trim) {
    Some(wanted) if wanted != "" ->
      case
        list.filter(providers, fn(provider) {
          string.lowercase(provider.kind) == string.lowercase(wanted)
        })
      {
        [] -> Error("no enabled worktree provider for kind: " <> wanted)
        chosen -> Ok(chosen)
      }
    _ -> Ok(providers)
  }
}

fn optional(
  name: String,
  of: decode.Decoder(a),
  next: fn(Option(a)) -> decode.Decoder(b),
) -> decode.Decoder(b) {
  decode.optional_field(name, None, decode.optional(of), next)
}

fn effective_cwd(
  db: storage.Storage,
  session: String,
  cwd: Option(String),
) -> Result(String, String) {
  case cwd |> option.map(string.trim) {
    Some("/" <> _ as given) -> Ok(given)
    Some(given) if given != "" ->
      session_cwd(db, session)
      |> result.map(fn(base) {
        location.normalise_absolute_path(worktree.join_path(base, given))
      })
    _ -> session_cwd(db, session)
  }
}

fn session_cwd(db: storage.Storage, session: String) -> Result(String, String) {
  use rows <- result.try(storage.read(
    db,
    "SELECT COALESCE(desired_workspace, cwd) FROM sessions WHERE id=?",
    [sqlight.text(session)],
    decode.at([0], decode.string),
  ))
  list.first(rows) |> result.replace_error("session not found")
}

fn of_session(
  db: storage.Storage,
  session: String,
  to: Option(String),
  found: List(worktree.Worktree),
) -> Result(List(worktree.Worktree), String) {
  case to |> option.map(string.trim) {
    Some(target) if target != "" -> {
      use id <- result.try(case target {
        "self" -> Ok(session)
        _ ->
          family.resolve(storage.ledger(db), session, target)
          |> result.map(fn(address) { address.session })
      })
      use cwd <- result.map(session_cwd(db, id))
      list.filter(found, fn(wt) {
        wt.session == Some(id)
        || wt.workspace == cwd
        || wt.path == cwd
        || string.starts_with(cwd, wt.path <> "/")
      })
    }
    _ -> Ok(found)
  }
}

fn listed(db: storage.Storage, found: List(worktree.Worktree)) -> json.Json {
  let ids =
    list.filter_map(found, fn(wt) { option.to_result(wt.session, Nil) })
    |> list.unique
  let marks = list.map(ids, fn(_) { "?" }) |> string.join(",")
  let owners =
    storage.read(
      db,
      "SELECT s.id, COALESCE(f.name, NULLIF(s.name, ''), s.title), s.cwd FROM sessions s LEFT JOIN session_family f ON f.session = s.id WHERE s.id IN ("
        <> marks
        <> ")",
      list.map(ids, sqlight.text),
      {
        use id <- decode.field(0, decode.string)
        use name <- decode.field(1, decode.string)
        use cwd <- decode.field(2, decode.string)
        decode.success(#(id, name, cwd))
      },
    )
    |> result.unwrap([])
  json.object([
    #("worktrees", json.array(found, worktree.to_json)),
    #(
      "sessions",
      json.object(
        list.map(owners, fn(owner) {
          #(
            owner.0,
            json.object([
              #("id", json.string(owner.0)),
              #("name", json.string(owner.1)),
              #("cwd", json.string(owner.2)),
            ]),
          )
        }),
      ),
    ),
  ])
}

/// The host capabilities this extension uses: it uses the worktree providers
/// and their followers.
pub const uses = [capability.Providers]
