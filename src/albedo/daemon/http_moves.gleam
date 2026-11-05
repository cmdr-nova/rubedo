//// Move routes on the source daemon: the preflight a client asks before it
//// offers a move, the move itself (`daemon/moves.gleam` drives it), and the
//// protocol a target answers to a source's preflight.

import albedo/daemon/http_api
import albedo/daemon/http_transfers
import albedo/daemon/moves
import albedo/daemon/registry
import albedo/daemon/transfers
import albedo/harness/runtime
import albedo/transfer
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/result
import mist

fn failure(refusal: transfers.Refusal) -> http_api.Failure {
  let status = case refusal.code {
    "transfer_not_found" | "session_not_found" -> 404
    "transfer_conflict" | "move_in_progress" | "session_moved" -> 409
    "invalid_request" -> 400
    _ -> 500
  }
  http_api.Failure(status, refusal.code, refusal.detail)
}

fn host(
  registry: Subject(registry.Message),
) -> Result(runtime.Runtime, http_api.Failure) {
  registry.host(registry) |> result.map_error(http_api.failure)
}

/// `GET /transfers/protocol`: the transfer protocol this daemon speaks.
pub fn protocol() -> response.Response(mist.ResponseData) {
  http_api.reply(200, json.object([#("protocol", json.int(transfer.protocol))]))
}

/// `GET /transfers/preflight?session_id=&target=`: whether the session could
/// move there now; a target out of reach is `available: false`, not an error.
pub fn preflight(
  registry: Subject(registry.Message),
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    use parameters <- result.try(
      http_api.parameters(req, ["session_id", "target"]),
    )
    use #(session, target) <- result.try(
      case
        list.key_find(parameters, "session_id"),
        list.key_find(parameters, "target")
      {
        Ok(session), Ok(target) -> Ok(#(session, target))
        _, _ -> Error(http_api.invalid("session_id and target are required"))
      },
    )
    use host <- result.try(host(registry))
    use found <- result.try(
      moves.preflight(runtime.ledger(host), session, target)
      |> result.map_error(failure),
    )
    Ok(http_api.reply(
      200,
      json.object([
        #("available", json.bool(found.available)),
        #("reason", json.nullable(found.reason, json.string)),
        #(
          "target_daemon",
          json.object([
            #("host", json.string(found.host)),
            #("protocol", json.nullable(found.protocol, json.int)),
            #("home", json.nullable(found.home, json.string)),
          ]),
        ),
        #("bytes", json.null()),
        #("sessions", json.array(found.sessions, json.string)),
      ]),
    ))
  })
}

/// `POST /sessions/{id}/move` with `{"transfer_id", "target"}`: 202 and the
/// move, which goes on whether or not the client stays.
pub fn start(
  config: registry.Config,
  registry: Subject(registry.Message),
  session: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    use #(id, target) <- result.try(
      http_api.body(req, ["transfer_id", "target"], {
        use id <- decode.field("transfer_id", decode.string)
        use target <- decode.field("target", decode.string)
        decode.success(#(id, target))
      }),
    )
    use host <- result.try(host(registry))
    moves.start(
      config.home,
      runtime.ledger(host),
      http_transfers.adapters(host),
      id,
      session,
      target,
    )
    |> result.map(fn(move) { http_api.reply(202, moves.encode(move)) })
    |> result.map_error(failure)
  })
}

/// `GET /transfers/{id}`: a move this daemon drives.
pub fn read(
  registry: Subject(registry.Message),
  id: String,
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    use host <- result.try(host(registry))
    moves.read(runtime.ledger(host), id)
    |> result.map(fn(move) { http_api.reply(200, moves.encode(move)) })
    |> result.map_error(failure)
  })
}
