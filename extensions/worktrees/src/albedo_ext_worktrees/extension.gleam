import albedo_ext_worktrees/transfer
import albedo_sdk/capability
import albedo_sdk/extension
import albedo_sdk/family
import albedo_sdk/host
import albedo_sdk/location
import albedo_sdk/rpc
import albedo_sdk/sessions
import albedo_sdk/storage
import albedo_sdk/worktree.{type Worktrees}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub fn extension() -> extension.Extension {
  extension.Extension(
    "worktrees",
    "Create, inspect, query, and remove isolated version-control worktrees.",
    [],
    [
      extension.TransferPlugin(transfer.adapter()),
      extension.ToolPlugin(
        extension.ToolContribution(
          ..extension.empty_tool_contribution,
          instructions:,
          python_modules: ["worktrees"],
          routes: [
            #("worktrees", fn(context: host.Context, method, args) {
              handle(
                context.storage,
                context.worktrees,
                context.session,
                method,
                args,
              )
            }),
          ],
        ),
      ),
      extension.ManagedPlugin(fn(preparation) {
        let extension.Preparation(
          storage:,
          session:,
          workspace:,
          worktrees:,
          ..,
        ) = preparation
        Ok(case worktrees.for_session(storage, session, workspace) {
          Some(wt) ->
            extension.Managed(..extension.empty(), context: context(wt))
          None -> extension.empty()
        })
      }),
    ],
    // The host owns the worktrees table and clears a deleted session's
    // worktrees itself (core's harness/worktree).
    extension.no_initialise,
    tables: [],
    uses:,
  )
}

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
  worktrees: Worktrees,
  session: String,
  method: String,
  args: decode.Dynamic,
) -> Result(json.Json, #(String, String)) {
  dispatch(db, worktrees, session, method, args)
  |> result.map_error(fn(message) { #("worktree", message) })
}

fn dispatch(
  db: storage.Storage,
  worktrees: Worktrees,
  session: String,
  method: String,
  args: decode.Dynamic,
) -> Result(json.Json, String) {
  case method {
    "worktrees.create" -> {
      use #(name, revision, branch, kind, cwd) <- result.try(rpc.args(
        args,
        ["name", "revision", "branch", "kind", "cwd"],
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
      worktrees.create(
        db,
        worktree.Request(
          origin:,
          name:,
          revision:,
          branch:,
          kind:,
          created_by: Some(session),
        ),
      )
      |> result.map(worktree.to_json)
    }
    "worktrees.get" -> {
      use #(target, cwd) <- result.try(rpc.args(
        args,
        ["target", "cwd"],
        {
          use target <- decode.field("target", decode.string)
          use cwd <- optional("cwd", decode.string)
          decode.success(#(target, cwd))
        },
        "worktrees.get takes a target string and an optional cwd",
      ))
      use origin <- result.try(effective_cwd(db, session, cwd))
      worktrees.get(db, origin, target)
      |> result.map(worktree.to_json)
    }
    "worktrees.list" -> {
      use #(cwd, repo, all, to) <- result.try(rpc.args(
        args,
        ["cwd", "repo", "all", "to"],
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
      use found <- result.try(worktrees.list(db, origin, repo, all))
      use kept <- result.map(of_session(db, session, to, found))
      listed(db, kept)
    }
    "worktrees.remove" -> {
      use #(target, force, cwd) <- result.try(rpc.args(
        args,
        ["target", "force", "cwd"],
        {
          use target <- decode.field("target", decode.string)
          use force <- decode.optional_field("force", False, decode.bool)
          use cwd <- optional("cwd", decode.string)
          decode.success(#(target, force, cwd))
        },
        "worktrees.remove takes a target string, an optional force bool, and an optional cwd",
      ))
      use origin <- result.try(effective_cwd(db, session, cwd))
      worktrees.remove(db, origin, target, force)
      |> result.map(json.bool)
    }
    _ -> Error("unknown host operation")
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
  use found <- result.try(sessions.describe(db, [session]))
  list.first(found)
  |> result.map(fn(summary) { summary.workspace })
  |> result.replace_error("session not found")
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
          family.resolve(db, session, target)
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
  let owners =
    sessions.describe(db, ids)
    |> result.unwrap([])
    |> list.map(fn(summary) {
      #(summary.names.id, sessions.label(summary.names), summary.cwd)
    })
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

/// The host capabilities this extension uses: it creates, finds and removes
/// worktrees through the host's worktree service, and it lists worktrees with
/// the sessions working in them and resolves a session filter by family name.
const uses = [capability.Sessions, capability.Worktrees]
