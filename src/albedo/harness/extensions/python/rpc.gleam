import albedo/daemon/store
import albedo/harness/extensions/python/cells as journal
import albedo/harness/extensions/python/kernel as python
import albedo/harness/sdk/rpc
import albedo/harness/sdk/wake
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result

/// Session metadata is requested by plugins at boot, not injected into the kernel environment.
pub fn session(
  cwd: String,
  method: String,
  _args: dynamic.Dynamic,
) -> Result(json.Json, #(String, String)) {
  case method {
    "session.cwd" -> Ok(json.string(cwd))
    _ -> Error(#("session", "unknown session operation"))
  }
}

pub fn handle(
  store: store.Store,
  session: String,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, #(String, String)) {
  rpc.serve(
    method,
    args,
    fn(method, args) {
      case method {
        "cells.completed" -> {
          let decoder = {
            use display <- decode.field("display", decode.string)
            use text <- decode.field("text", decode.string)
            decode.success(#(display, text))
          }
          use #(display, text) <- result.try(parse(args, decoder))
          case wake.deliver(session, "cell", display, text) {
            wake.Queued(id) -> Ok(json.string(id))
            wake.Unavailable(reason) -> Error(reason)
          }
        }
        "cells.withdraw" -> {
          use ids <- result.try(parse(args, ids_decoder()))
          wake.withdraw(session, ids) |> result.replace(json.null())
        }
        "cells.waiting" -> {
          use ids <- result.try(parse(args, ids_decoder()))
          wake.waiting(store, session, ids)
          |> result.map(json.array(_, json.string))
        }
        "cells.list" -> {
          let limit =
            decode.run(
              args,
              decode.optional_field("limit", 20, decode.int, decode.success),
            )
            |> result.unwrap(20)
          case limit < 1 || limit > 200 {
            True -> Error("1 <= limit <= 200 required")
            False ->
              journal.recent(store, session, limit)
              |> result.map(json.array(_, summary_json))
          }
        }
        "cells.read"
        | "cells.trace"
        | "cells.draft"
        | "cells.prepare"
        | "cells.started"
        | "cells.finish" -> cells(store, session, method, args)
        _ -> Error("unknown cells operation")
      }
    },
    fn(message) {
      case message {
        _ if message == journal.already_finished -> #("finished", message)
        _ -> #("cell", message)
      }
    },
  )
}

/// A cell without its source: what `cells.info` and `cells.list` show.
fn summary_json(cell: journal.Cell) -> json.Json {
  json.object([
    #("id", json.string(cell.id)),
    #("status", json.string(status(cell))),
    #("started", json.bool(cell.started)),
    #("parent", json.nullable(cell.parent, json.string)),
    #("finished", json.bool(cell.outcome != None)),
    #("duration", json.nullable(duration(cell), json.float)),
    #("first_line", json.string(journal.first_line(cell.source))),
  ])
}

/// Wall seconds a finished cell ran, when its outcome recorded them.
fn duration(cell: journal.Cell) -> Option(Float) {
  case cell.outcome {
    Some(Ok(outcome)) -> outcome.duration
    _ -> None
  }
}

/// ok, error, or interrupted once finished; lost or unavailable when the
/// kernel could not run it; started when it began without a recorded end
/// (effects unknown); saved when it never started.
fn status(cell: journal.Cell) -> String {
  case cell.outcome, cell.started {
    Some(Ok(outcome)), _ -> python.status_name(outcome.status)
    Some(Error(python.Lost)), _ -> "lost"
    Some(Error(_)), _ -> "unavailable"
    None, True -> "started"
    None, False -> "saved"
  }
}

fn parse(
  args: dynamic.Dynamic,
  decoder: decode.Decoder(a),
) -> Result(a, String) {
  rpc.args(args, decoder, "invalid cell arguments")
}

fn replacements_decoder() -> decode.Decoder(List(#(String, String))) {
  let pair = {
    use old <- decode.field(0, decode.string)
    use new <- decode.field(1, decode.string)
    decode.success(#(old, new))
  }
  decode.field("replacements", decode.list(pair), decode.success)
}

fn cells(
  store: store.Store,
  session: String,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, String) {
  use id <- result.try(parse(
    args,
    decode.field("id", decode.string, decode.success),
  ))
  use cell <- result.try(journal.get(store, id))
  use _ <- result.try(case cell.session == session {
    True -> Ok(Nil)
    False -> Error("cell belongs to another session")
  })
  case method {
    "cells.read" -> Ok(to_json(cell))
    "cells.trace" ->
      journal.trace(store, id)
      |> option.to_result(
        "no trace for that cell; a trace is recorded when the cell finishes",
      )
    "cells.started" -> {
      use call <- result.try(parse(
        args,
        decode.optional_field(
          "call",
          None,
          decode.optional(decode.string),
          decode.success,
        ),
      ))
      journal.mark_started(store, id, call) |> result.replace(json.null())
    }
    "cells.finish" -> {
      use outcome <- result.try(parse(
        args,
        decode.field("outcome", python.outcome_decoder(), decode.success),
      ))
      case outcome.id == id {
        True ->
          journal.settle(store, id, Ok(outcome), [], None)
          |> result.replace(json.null())
        False -> Error("cell result id differs")
      }
    }
    "cells.draft" -> {
      use replacements <- result.try(parse(args, replacements_decoder()))
      journal.draft(store, id, replacements) |> result.map(json.string)
    }
    "cells.prepare" -> {
      let decoder = {
        use replacements <- decode.then(replacements_decoder())
        use allow <- decode.field("allow_partial", decode.bool)
        decode.success(#(replacements, allow))
      }
      use #(replacements, allow) <- result.try(parse(args, decoder))
      journal.prepare(store, id, replacements, allow) |> result.map(to_json)
    }
    _ -> Error("unknown cell operation")
  }
}

fn to_json(cell: journal.Cell) -> json.Json {
  json.object([
    #("id", json.string(cell.id)),
    #("source", json.string(cell.source)),
    #("started", json.bool(cell.started)),
    #("parent", json.nullable(cell.parent, json.string)),
    #("finished", json.bool(cell.outcome != None)),
    #("status", json.string(status(cell))),
    #("duration", json.nullable(duration(cell), json.float)),
  ])
}

fn ids_decoder() -> decode.Decoder(List(String)) {
  decode.field("ids", decode.list(decode.string), decode.success)
}
