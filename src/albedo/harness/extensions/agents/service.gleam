//// The agents routes a daemon serves to the one its sessions moved from:
//// that daemon authorized a handle call there and asks it here, through its
//// relay. `act` is the call itself, shared with the tool.

import albedo/daemon/agents
import albedo/daemon/family
import albedo/daemon/http_api
import albedo/daemon/store
import albedo/harness/extension
import albedo/harness/rpc
import albedo/harness/search
import albedo/harness/tool
import gleam/bit_array
import gleam/dynamic
import gleam/dynamic/decode
import gleam/http.{Post}
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import mist

pub fn handle(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
  _live: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  case dispatch(daemon, path, req) {
    Ok(value) -> http_api.reply(200, value)
    Error(failure) -> http_api.fail(failure)
  }
}

/// `POST /sessions/{id}/{op}` with a handle call's own arguments.
fn dispatch(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
) -> Result(json.Json, http_api.Failure) {
  case req.method, path {
    Post, ["sessions", target, op] -> {
      use args <- result.try(
        bit_array.to_string(req.body)
        |> result.try(fn(text) {
          json.parse(text, decode.dynamic) |> result.replace_error(Nil)
        })
        |> result.replace_error(http_api.invalid("the body must be JSON")),
      )
      act(daemon.ledger, "", target, op, args)
      |> result.map_error(http_api.Failure(422, "agents_refused", _))
    }
    _, _ -> Error(http_api.Failure(404, "not_found", "no such agents route"))
  }
}

/// One handle call on `target` for `caller`, once authorized: here by
/// `dispatch`, or by the daemon a moved session left, which authorized it
/// there (`dispatch`).
pub fn act(
  db: store.Store,
  caller: String,
  target: String,
  op: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, String) {
  case op {
    "switch" -> {
      use model <- result.try(text(args, "model"))
      use changed <- result.try(
        agents.call(agents.Switch(caller, target, model)),
      )
      case changed {
        agents.Switched(model, pending) ->
          Ok(
            json.object([
              #("model", json.string(model)),
              #("pending", json.bool(pending)),
            ]),
          )
        _ -> Error("switch answered unexpectedly")
      }
    }
    "close" ->
      agents.call(agents.Close(target))
      |> result.replace(json.bool(True))
    "cancel" -> {
      use tree <- result.try(tree_flag(args))
      use child <- result.try(family.get(db, target))
      case child {
        Some(member) -> stop_all(db, [member], tree)
        None ->
          agents.call(agents.Stop(target))
          |> result.replace(json.array([], json.string))
      }
    }
    "messages" -> {
      use #(seq, through, offset, limit) <- result.try(rpc.args(
        args,
        {
          use seq <- decode.field("seq", decode.int)
          use through <- decode.field("through", decode.optional(decode.int))
          use offset <- decode.field("offset", decode.int)
          use limit <- decode.field("limit", decode.int)
          decode.success(#(seq, through, offset, limit))
        },
        "seq, offset and limit must be integers; through an integer or null",
      ))
      tool.transcript_read(db, target, seq, through, offset, limit)
    }
    "search_messages" -> {
      use #(pattern, limit, offset, after, before) <- result.try(rpc.args(
        args,
        {
          use pattern <- decode.field("pattern", decode.string)
          use limit <- decode.field("limit", decode.int)
          use offset <- decode.field("offset", decode.int)
          use after <- decode.field("after_seq", decode.optional(decode.int))
          use before <- decode.field("before_seq", decode.optional(decode.int))
          decode.success(#(pattern, limit, offset, after, before))
        },
        "pattern must be a string; limit and offset integers; after_seq and before_seq integers or null",
      ))
      search.transcript_grep(
        db,
        target,
        pattern,
        limit,
        offset,
        after,
        before,
        target == caller,
      )
    }
    _ -> Error("unknown agents call " <> op)
  }
}

pub fn tree_flag(args: dynamic.Dynamic) -> Result(Bool, String) {
  rpc.args(
    args,
    decode.field("tree", decode.bool, decode.success),
    "tree must be a boolean",
  )
}

/// Interrupts each member's running turn, and with `tree` the turns of
/// everything beneath it, parents first so none can answer a stop by spawning.
/// Answers the sessions that were running.
pub fn stop_all(
  db: store.Store,
  members: List(family.Member),
  tree: Bool,
) -> Result(json.Json, String) {
  use stopped <- result.try(stop_each(db, members, tree))
  Ok(json.array(stopped, json.string))
}

fn stop_each(
  db: store.Store,
  members: List(family.Member),
  tree: Bool,
) -> Result(List(String), String) {
  list.try_fold(members, [], fn(stopped, member) {
    use reply <- result.try(agents.call(agents.Stop(member.session)))
    let running = case reply {
      agents.Stopped(running) -> running
      _ -> False
    }
    let stopped = case running {
      True -> list.append(stopped, [member.session])
      False -> stopped
    }
    case tree {
      False -> Ok(stopped)
      True -> {
        use below <- result.try(family.children(db, member.session))
        use more <- result.try(stop_each(db, below, tree))
        Ok(list.append(stopped, more))
      }
    }
  })
}

pub fn text(args: dynamic.Dynamic, name: String) -> Result(String, String) {
  rpc.args(
    args,
    decode.field(name, decode.string, decode.success),
    name <> " must be a string",
  )
}
