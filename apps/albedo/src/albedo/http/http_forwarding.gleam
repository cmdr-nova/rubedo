//// Routes a daemon serves to the one its sessions moved from, through that
//// daemon's relay: letters pushed here, the long-poll that collects letters
//// for it, and the relatives it left behind (`transfer/forwarding.gleam`).

import albedo/http/http_api
import albedo/refusal
import albedo/runtime
import albedo/session/family
import albedo/session/registry
import albedo/transfer/forwarding
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/session_identity as identity
import albedo_sdk/store
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/result
import mist

fn ledger(
  registry: Subject(registry.Message),
) -> Result(store.Store, sdk_http_api.Failure) {
  registry.host(registry)
  |> result.map(runtime.ledger)
  |> result.map_error(refusal.failure)
}

/// `POST /mail/forwarded`: letters from a daemon this one's sessions moved
/// from, each admitted once by its id.
pub fn admit(
  registry: Subject(registry.Message),
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    use #(origin, host, letters) <- result.try(
      sdk_http_api.body(req, ["origin", "host", "letters"], {
        use origin <- decode.field("origin", decode.string)
        use host <- decode.field("host", decode.string)
        use letters <- decode.field(
          "letters",
          decode.list(forwarding.wire_decoder()),
        )
        decode.success(#(origin, host, letters))
      }),
    )
    use db <- result.try(ledger(registry))
    let acks = forwarding.admit(db, origin, host, letters)
    Ok(sdk_http_api.reply(
      200,
      json.object([#("acks", json.array(acks, forwarding.ack_json))]),
    ))
  })
}

/// `POST /mail/forwarded/collect`: settles what the caller admitted, then
/// answers the letters waiting for it, held until one is or `wait_ms` ends.
pub fn collect(
  registry: Subject(registry.Message),
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    use #(origin, host, acks, wait) <- result.try(
      sdk_http_api.body(req, ["origin", "host", "acks", "wait_ms"], {
        use origin <- decode.field("origin", decode.string)
        use host <- decode.field("host", decode.string)
        use acks <- decode.field("acks", decode.list(forwarding.ack_decoder()))
        use wait <- decode.field("wait_ms", decode.int)
        decode.success(#(origin, host, acks, wait))
      }),
    )
    use db <- result.try(ledger(registry))
    forwarding.collect(db, origin, host, acks, wait)
    |> result.map(fn(letters) {
      sdk_http_api.reply(
        200,
        json.object([#("letters", forwarding.wires_json(letters))]),
      )
    })
    |> result.map_error(fn(reason) {
      sdk_http_api.Failure(503, "storage_failed", reason)
    })
  })
}

/// `POST /transfers/{id}/import/family`: the relatives each moved session
/// left on the source, with the source's identity and host.
pub fn family(
  registry: Subject(registry.Message),
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    use #(origin, host, stubs) <- result.try(
      sdk_http_api.body(req, ["origin", "host", "stubs"], {
        use origin <- decode.field("origin", decode.string)
        use host <- decode.field("host", decode.string)
        use stubs <- decode.field(
          "stubs",
          decode.list({
            use session <- decode.field("session_id", decode.string)
            use member <- decode.field("member", decode.string)
            use relation <- decode.field("relation", decode.string)
            use name <- decode.field("name", decode.string)
            decode.success(#(session, member, relation, name))
          }),
        )
        decode.success(#(origin, host, stubs))
      }),
    )
    use _ <- result.try(
      list.try_each(stubs, fn(stub) {
        case stub.2 {
          "parent" | "child" | "sibling" -> Ok(Nil)
          _ -> Error(sdk_http_api.invalid("invalid stub relation: " <> stub.2))
        }
      }),
    )
    use db <- result.try(ledger(registry))
    let recorded =
      list.group(stubs, fn(stub) { stub.0 })
      |> dict.to_list
      |> list.try_each(fn(entry) {
        let #(session, found) = entry
        family.record_stubs(
          db,
          session,
          list.map(found, fn(stub) {
            identity.Stub(stub.1, stub.2, stub.3, origin, host)
          }),
        )
      })
    case recorded {
      Ok(_) ->
        Ok(sdk_http_api.reply(
          200,
          json.object([#("recorded", json.int(list.length(stubs)))]),
        ))
      Error(family.UnknownSession(session)) ->
        Error(sdk_http_api.invalid("unknown session: " <> session))
      Error(family.StubStorage(reason)) ->
        Error(sdk_http_api.Failure(503, "storage_failed", reason))
    }
  })
}
