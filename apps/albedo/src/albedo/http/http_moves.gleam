//// Move routes on the source daemon: the preflight a client asks before it
//// offers a move, the move itself (`transfer/moves.gleam` drives it), and the
//// protocol a target answers to a source's preflight.

import albedo/http/http_acp
import albedo/http/http_api
import albedo/http/http_transfers
import albedo/refusal
import albedo/runtime
import albedo/session/child_models
import albedo/session/registry
import albedo/transfer/moves
import albedo/transfer/transfer as core_transfer
import albedo/transfer/transfers
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/transfer
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import mist

fn failure(refusal: transfers.Refusal) -> sdk_http_api.Failure {
  let status = case refusal.code {
    "transfer_not_found" | "session_not_found" -> 404
    "transfer_conflict"
    | "move_in_progress"
    | "session_moved"
    | "transfer_state" -> 409
    "invalid_request" -> 400
    "profile_unavailable" -> 422
    _ -> 500
  }
  sdk_http_api.Failure(status, refusal.code, refusal.detail)
}

fn host(
  registry: Subject(registry.Message),
) -> Result(runtime.Runtime, sdk_http_api.Failure) {
  registry.host(registry) |> result.map_error(refusal.failure)
}

/// `GET /transfers/protocol`: the transfer protocol this daemon speaks.
pub fn protocol() -> response.Response(mist.ResponseData) {
  sdk_http_api.reply(
    200,
    json.object([#("protocol", json.int(transfer.protocol))]),
  )
}

/// `GET /transfers/preflight?session_id=&target=`: whether the session could
/// move there now; a target out of reach is `available: false`, not an error.
pub fn preflight(
  config: registry.Config,
  registry: Subject(registry.Message),
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    use parameters <- result.try(
      sdk_http_api.parameters(req, ["session_id", "target"]),
    )
    use #(session, target) <- result.try(
      case
        list.key_find(parameters, "session_id"),
        list.key_find(parameters, "target")
      {
        Ok(session), Ok(target) -> Ok(#(session, target))
        _, _ ->
          Error(sdk_http_api.invalid("session_id and target are required"))
      },
    )
    use host <- result.try(host(registry))
    use found <- result.try(
      moves.preflight(
        runtime.ledger(host),
        config.home,
        http_transfers.adapters(host),
        session,
        target,
      )
      |> result.map_error(failure),
    )
    Ok(sdk_http_api.reply(
      200,
      json.object([
        #("available", json.bool(found.available)),
        #("reason", json.nullable(found.reason, json.string)),
        #("code", json.nullable(found.code, json.string)),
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
        #("runs_there", json.array(found.runs_there, runs_json)),
      ]),
    ))
  })
}

fn runs_json(run: moves.RunsThere) -> json.Json {
  json.object([
    #("session_id", json.string(run.session)),
    #("name", json.string(run.name)),
    #("ok", json.bool(run.ok)),
    #("profile", json.string(run.profile)),
    #("model", json.string(run.model)),
    #("reason", json.nullable(run.reason, json.string)),
    #("alternatives", json.array(run.alternatives, json.string)),
  ])
}

/// `POST /sessions/{id}/move` with `{"transfer_id", "target"}` and optional
/// `profiles` (session id to the target's profile): 202 and the move, which
/// goes on whether or not the client stays.
pub fn start(
  config: registry.Config,
  registry: Subject(registry.Message),
  session: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    // Moving an editor-owned session takes it from the editor, so only the
    // attachment holder may, as for its configuration.
    use _ <- result.try(http_acp.guard_unless_holder(registry, session, req))
    use #(id, target, profiles) <- result.try(
      sdk_http_api.body(req, ["transfer_id", "target", "profiles"], {
        use id <- decode.field("transfer_id", decode.string)
        use target <- decode.field("target", decode.string)
        use profiles <- decode.optional_field(
          "profiles",
          [],
          decode.dict(decode.string, decode.string) |> decode.map(dict.to_list),
        )
        decode.success(#(id, target, profiles))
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
      profiles,
    )
    |> result.map(fn(move) { sdk_http_api.reply(202, moves.encode(move)) })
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
    |> result.map(fn(move) { sdk_http_api.reply(200, moves.encode(move)) })
    |> result.map_error(failure)
  })
}

/// `POST /transfers/{id}/finish`: disarms the source's bindings and finishes
/// the move; the move as it stands after the attempt.
pub fn finish(
  registry: Subject(registry.Message),
  id: String,
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    use host <- result.try(host(registry))
    moves.finish(runtime.ledger(host), http_transfers.adapters(host), id)
    |> result.map(fn(move) { sdk_http_api.reply(200, moves.encode(move)) })
    |> result.map_error(failure)
  })
}

/// `POST /transfers/runs-there` on the target: for each session moving here,
/// whether its profile here offers its model, and which profiles do.
pub fn runs_there(
  config: registry.Config,
  registry: Subject(registry.Message),
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    use wants <- result.try(
      sdk_http_api.body(req, ["sessions"], {
        use wants <- decode.field(
          "sessions",
          decode.list(http_transfers.want_decoder()),
        )
        decode.success(wants)
      }),
    )
    use host <- result.try(host(registry))
    let fits = child_models.fits(host, config.home, wants)
    Ok(sdk_http_api.reply(
      200,
      json.object([#("sessions", json.array(fits, fit_json))]),
    ))
  })
}

fn fit_json(fit: child_models.Fit) -> json.Json {
  let problem = case fit.ok, fit.has_profile {
    True, _ -> None
    False, False -> Some("no_profile")
    False, True -> Some("no_model")
  }
  json.object([
    #("session_id", json.string(fit.session)),
    #("ok", json.bool(fit.ok)),
    #("profile", json.string(fit.profile)),
    #("model", json.string(fit.model)),
    #("problem", json.nullable(problem, json.string)),
    #("alternatives", json.array(fit.alternatives, json.string)),
  ])
}

/// `POST /transfers/{id}/import/occurrences` on the target: what the source
/// delivered after its export, for this daemon to skip.
pub fn occurrences(
  registry: Subject(registry.Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    use occurrences <- result.try(
      sdk_http_api.body(req, ["occurrences"], {
        use occurrences <- decode.field(
          "occurrences",
          decode.list({
            use kind <- decode.field("kind", decode.string)
            use origin <- decode.field("origin", decode.string)
            use key <- decode.field("key", decode.string)
            use detail <- decode.optional_field(
              "detail",
              None,
              decode.optional(decode.string),
            )
            decode.success(transfer.Occurrence(
              transfer.parse_kind(kind) |> result.unwrap(transfer.Schedule),
              origin,
              key,
              detail,
            ))
          }),
        )
        decode.success(occurrences)
      }),
    )
    use host <- result.try(host(registry))
    transfers.record_occurrences(
      runtime.ledger(host),
      core_transfer.adapters(host),
      id,
      occurrences,
    )
    |> result.map(fn(recorded) {
      sdk_http_api.reply(200, json.object([#("recorded", json.int(recorded))]))
    })
    |> result.map_error(failure)
  })
}
