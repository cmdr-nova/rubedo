//// Python hooks a session sets for itself from its kernel, kept until the
//// session is deleted. The daemon keeps each one's source, a plain
//// module-level `def` or `async def`, and the kernel runs it in the
//// session's namespace (`running`), rebuilding it from that source after a
//// restart. A session cannot register a command, so text the model reads
//// can never start a host process this way.

import albedo_ext_hooks/generated/sql/session_sql
import albedo_ext_hooks/running
import albedo_sdk/host
import albedo_sdk/rpc
import albedo_sdk/storage
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/result
import gleam/string

/// The table hooks keeps: each session's own hooks.
pub const tables = ["session_hooks"]

/// The events a session hook may name.
const events = [
  "PreCompact", "PostCompact", "UserPromptSubmit", "PreToolUse", "PostToolUse",
  "Stop",
]

const max_hooks = 64

const max_source_bytes = 16_384

const max_name_bytes = 64

pub type Hook {
  Hook(name: String, event: String, matcher: String, source: String)
}

fn list(
  handle: storage.Storage,
  session: String,
) -> Result(List(Hook), String) {
  storage.reading(handle, session_sql.list(db: _, session:))
  |> result.map(
    list.map(_, fn(row) { Hook(row.name, row.event, row.matcher, row.source) }),
  )
}

/// The session's hooks for `event`, by name.
pub fn for_event(
  handle: storage.Storage,
  session: String,
  event: String,
) -> Result(List(Hook), String) {
  use hooks <- result.map(list(handle, session))
  list.filter(hooks, fn(hook) { hook.event == event })
}

/// The `hooks.*` host route the kernel's `hooks` binding calls: the saved
/// hooks, and the answers and questions of a run `running` waits on.
pub fn route(waits: running.Waits) -> host.Route {
  #("hooks", fn(context: host.Context, method, args) {
    case method {
      "hooks.answer" | "hooks.started" | "hooks.ask" ->
        running.handle(waits, context.session, method, args)
      _ -> handle(context.storage, context.session, method, args)
    }
  })
}

fn handle(
  handle: storage.Storage,
  session: String,
  method: String,
  args: Dynamic,
) -> Result(json.Json, #(String, String)) {
  let invalid = #("invalid", "invalid hooks arguments")
  case method {
    "hooks.list" -> {
      use hooks <- result.try(list(handle, session) |> stored)
      Ok(json.array(hooks, to_json))
    }
    "hooks.set" -> {
      use hook <- result.try(rpc.args(
        args,
        ["name", "event", "matcher", "source"],
        {
          use name <- decode.field("name", decode.string)
          use event <- decode.field("event", decode.string)
          use matcher <- decode.field("matcher", decode.string)
          use source <- decode.field("source", decode.string)
          decode.success(Hook(name, event, matcher, source))
        },
        invalid,
      ))
      use hook <- result.try(valid(hook))
      use hooks <- result.try(list(handle, session) |> stored)
      use <- full(hooks, hook.name)
      use _ <- result.try(
        storage.writing(handle, session_sql.set(
          db: _,
          session:,
          name: hook.name,
          event: hook.event,
          matcher: hook.matcher,
          source: hook.source,
        ))
        |> stored,
      )
      Ok(to_json(hook))
    }
    "hooks.remove" -> {
      use name <- result.try(rpc.args(
        args,
        ["name"],
        decode.field("name", decode.string, decode.success),
        invalid,
      ))
      use removed <- result.try(
        storage.writing(handle, session_sql.remove(db: _, session:, name:))
        |> stored,
      )
      Ok(json.bool(removed != []))
    }
    "hooks.clear" -> {
      use _ <- result.try(
        storage.writing(handle, session_sql.clear(db: _, session:)) |> stored,
      )
      Ok(json.null())
    }
    _ -> Error(#("unknown_method", "Unknown hooks method: " <> method))
  }
}

fn stored(outcome: Result(a, String)) -> Result(a, #(String, String)) {
  result.map_error(outcome, fn(why) { #("storage", why) })
}

fn valid(hook: Hook) -> Result(Hook, #(String, String)) {
  let refuse = fn(why) { Error(#("invalid", why)) }
  let name = string.trim(hook.name)
  case name, string.trim(hook.source) {
    "", _ -> refuse("a hook needs a name")
    _, "" -> refuse("a hook needs the source of its function")
    _, _ ->
      case
        list.contains(events, hook.event),
        string.code_unit_size(name) <= max_name_bytes,
        string.code_unit_size(hook.source) <= max_source_bytes
      {
        False, _, _ ->
          refuse("session hooks run on " <> string.join(events, ", "))
        _, False, _ -> refuse("a hook name is at most 64 bytes")
        _, _, False -> refuse("a hook's source is at most 16 KiB")
        True, True, True -> Ok(Hook(..hook, name:))
      }
  }
}

/// Refuses a new hook past `max_hooks`; replacing one is always allowed.
fn full(
  hooks: List(Hook),
  name: String,
  then: fn() -> Result(json.Json, #(String, String)),
) -> Result(json.Json, #(String, String)) {
  use <- bool.guard(
    list.length(hooks) >= max_hooks
      && !list.any(hooks, fn(hook) { hook.name == name }),
    Error(#("invalid", "a session keeps at most 64 hooks")),
  )
  then()
}

pub fn to_json(hook: Hook) -> json.Json {
  json.object([
    #("name", json.string(hook.name)),
    #("event", json.string(hook.event)),
    #("matcher", json.string(hook.matcher)),
    #("source", json.string(hook.source)),
  ])
}
