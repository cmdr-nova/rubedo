//// Transfer routes: a source exports, a target stages, verifies and
//// activates. All answer under the daemon token.

import albedo/daemon/child_models
import albedo/daemon/refusal
import albedo/daemon/registry
import albedo/daemon/transfer as core_transfer
import albedo/daemon/transfers
import albedo/harness/runtime
import albedo/harness/sdk/http_api as sdk_http_api
import albedo/harness/sdk/profiles as configuration
import albedo/harness/sdk/transfer
import albedo_model as types
import gleam/bit_array
import gleam/bytes_tree
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import mist

/// The largest manifest a target takes.
pub const manifest_limit = 4_194_304

/// The largest segment chunk a target takes.
pub const chunk_limit = transfer.chunk_bytes

/// Every owner's transfer declarations: the core's, then each installed
/// extension's.
pub fn adapters(host: runtime.Runtime) -> List(transfer.Adapter) {
  core_transfer.adapters(host)
}

fn failure(refusal: transfers.Refusal) -> sdk_http_api.Failure {
  let status = case refusal.code {
    "transfer_not_found" | "session_not_found" | "segment_not_found" -> 404
    "transfer_conflict"
    | "session_busy"
    | "session_exists"
    | "transfer_state"
    | "segment_incomplete"
    | "segment_conflict"
    | "segment_invalid"
    | "transfer_collision" -> 409
    "transfer_version"
    | "transfer_unsupported"
    | "transfer_extension_unavailable"
    | "transfer_protocol" -> 422
    "transfer_space" | "transfer_quota" -> 507
    "invalid_request" | "invalid_manifest" -> 400
    _ -> 500
  }
  sdk_http_api.Failure(status, refusal.code, refusal.detail)
}

fn answer(
  outcome: Result(response.Response(mist.ResponseData), sdk_http_api.Failure),
) -> response.Response(mist.ResponseData) {
  case outcome {
    Ok(reply) -> reply
    Error(failure) -> sdk_http_api.fail(failure)
  }
}

fn host(
  registry: Subject(registry.Message),
) -> Result(runtime.Runtime, sdk_http_api.Failure) {
  registry.host(registry) |> result.map_error(refusal.failure)
}

/// `POST /transfers/{id}/export` with `{"session_id": ...}`.
pub fn export(
  config: registry.Config,
  registry: Subject(registry.Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  answer({
    use session <- result.try(sdk_http_api.body(
      req,
      ["session_id"],
      decode.field("session_id", decode.string, decode.success),
    ))
    use host <- result.try(host(registry))
    use manifest <- result.try(
      transfers.export(
        runtime.ledger(host),
        config.home,
        adapters(host),
        id,
        session,
      )
      |> result.map_error(failure),
    )
    Ok(sdk_http_api.raw(200, transfers.encode_manifest(manifest)))
  })
}

/// `GET /transfers/{id}/export`: the manifest, as the target must be given it.
pub fn exported(
  registry: Subject(registry.Message),
  id: String,
) -> response.Response(mist.ResponseData) {
  answer({
    use host <- result.try(host(registry))
    transfers.exported(runtime.ledger(host), id)
    |> result.map(sdk_http_api.raw(200, _))
    |> result.map_error(failure)
  })
}

/// `GET /transfers/{id}/export/segments/{index}?offset=`: raw segment bytes.
pub fn export_chunk(
  config: registry.Config,
  registry: Subject(registry.Message),
  id: String,
  index: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  answer({
    use #(index, offset) <- result.try(position(index, req))
    use host <- result.try(host(registry))
    use bytes <- result.try(
      transfers.export_chunk(
        runtime.ledger(host),
        config.home,
        id,
        index,
        offset,
      )
      |> result.map_error(failure),
    )
    Ok(
      response.new(200)
      |> response.set_header("content-type", "application/octet-stream")
      |> response.set_header("cache-control", "no-store")
      |> response.set_body(mist.Bytes(bytes_tree.from_bit_array(bytes))),
    )
  })
}

/// `PUT /transfers/{id}/import?workspace=` with the source's manifest as the
/// body; `workspace` is the absolute path the sessions activate into.
pub fn stage(
  config: registry.Config,
  registry: Subject(registry.Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  answer({
    use parameters <- result.try(sdk_http_api.parameters(req, ["workspace"]))
    use workspace <- result.try(
      list.key_find(parameters, "workspace")
      |> result.replace_error(sdk_http_api.invalid("workspace is required")),
    )
    use _ <- result.try(sdk_http_api.json_body(req))
    use text <- result.try(
      bit_array.to_string(req.body)
      |> result.replace_error(sdk_http_api.invalid("manifest is not UTF-8")),
    )
    use host <- result.try(host(registry))
    transfers.stage(
      runtime.ledger(host),
      config.home,
      adapters(host),
      quarantined(host),
      id,
      text,
      workspace,
    )
    |> result.map(status(config, _))
    |> result.map_error(failure)
  })
}

/// `POST /transfers/check` with a source's row shapes
/// (`transfers.encode_shape`): 200 when this daemon would stage them, else
/// the refusal staging would give. It reads table columns and nothing else.
pub fn check(
  registry: Subject(registry.Message),
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  answer({
    use _ <- result.try(sdk_http_api.parameters(req, []))
    use _ <- result.try(sdk_http_api.json_body(req))
    use text <- result.try(
      bit_array.to_string(req.body)
      |> result.replace_error(sdk_http_api.invalid("shape is not UTF-8")),
    )
    use host <- result.try(host(registry))
    transfers.check(
      runtime.ledger(host),
      adapters(host),
      quarantined(host),
      text,
    )
    |> result.map(fn(_) {
      sdk_http_api.reply(200, json.object([#("accepted", json.bool(True))]))
    })
    |> result.map_error(failure)
  })
}

/// The extensions built in here that failed to load.
fn quarantined(host: runtime.Runtime) -> List(String) {
  runtime.quarantined(host) |> list.map(fn(found) { found.name })
}

/// `GET /transfers/{id}/import`: what has arrived, to resume from.
pub fn staged(
  config: registry.Config,
  registry: Subject(registry.Message),
  id: String,
) -> response.Response(mist.ResponseData) {
  answer({
    use host <- result.try(host(registry))
    transfers.status(runtime.ledger(host), config.home, id)
    |> result.map(status(config, _))
    |> result.map_error(failure)
  })
}

/// `PUT /transfers/{id}/import/segments/{index}?offset=` with raw bytes.
pub fn receive(
  config: registry.Config,
  registry: Subject(registry.Message),
  id: String,
  index: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  answer({
    use #(index, offset) <- result.try(position(index, req))
    use host <- result.try(host(registry))
    transfers.receive(
      runtime.ledger(host),
      config.home,
      id,
      index,
      offset,
      req.body,
    )
    |> result.map(status(config, _))
    |> result.map_error(failure)
  })
}

/// `POST /transfers/{id}/import/ready`: verify everything; still inactive.
pub fn ready(
  config: registry.Config,
  registry: Subject(registry.Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  answer({
    use _ <- result.try(sdk_http_api.empty_body(req))
    use host <- result.try(host(registry))
    transfers.ready(runtime.ledger(host), config.home, id)
    |> result.map(status(config, _))
    |> result.map_error(failure)
  })
}

/// `POST /transfers/{id}/import/activate`: starts or resumes making a ready
/// import live; 202 with the status to poll. A body names what each session
/// runs on here (`sessions`) and the ones to switch profile (`profiles`);
/// a ready import whose sessions can't run here is refused (422
/// profile_unavailable) before anything applies.
pub fn activate(
  config: registry.Config,
  registry: Subject(registry.Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  answer({
    use #(wants, mapped) <- result.try(case bit_array.byte_size(req.body) {
      0 -> Ok(#([], []))
      _ ->
        sdk_http_api.body(req, ["sessions", "profiles"], {
          use wants <- decode.field("sessions", decode.list(want_decoder()))
          use mapped <- decode.optional_field(
            "profiles",
            [],
            decode.dict(decode.string, decode.string)
              |> decode.map(dict.to_list),
          )
          decode.success(#(wants, mapped))
        })
    })
    use host <- result.try(host(registry))
    let ledger = runtime.ledger(host)
    use found <- result.try(
      transfers.status(ledger, config.home, id) |> result.map_error(failure),
    )
    use profiles <- result.try(case found.state {
      transfers.Ready -> runnable(host, config.home, wants, mapped)
      _ -> Ok([])
    })
    transfers.activate(
      ledger,
      config.home,
      adapters(host),
      id,
      profiles,
      registry.adopt(registry, _),
    )
    |> result.map(status_with(config, 202, _))
    |> result.map_error(failure)
  })
}

fn unavailable(detail: String) -> Result(a, sdk_http_api.Failure) {
  Error(sdk_http_api.Failure(422, "profile_unavailable", detail))
}

/// One session's (id, profile, model) as a source names it.
pub fn want_decoder() -> decode.Decoder(#(String, String, String)) {
  use session <- decode.field("session_id", decode.string)
  use profile <- decode.field("profile", decode.string)
  use model <- decode.field("model", decode.string)
  decode.success(#(session, profile, model))
}

/// The profile switches to apply, (session, profile, protocol), once every
/// session in `wants` can run here on the profile it names.
fn runnable(
  host: runtime.Runtime,
  home: String,
  wants: List(#(String, String, String)),
  mapped: List(#(String, String)),
) -> Result(List(#(String, String, String)), sdk_http_api.Failure) {
  let fits = child_models.fits(host, home, wants)
  case list.find(fits, fn(fit) { !fit.ok }) {
    Ok(fit) if fit.has_profile ->
      unavailable(
        fit.session
        <> ": this daemon's "
        <> fit.profile
        <> " profile does not list "
        <> fit.model,
      )
    Ok(fit) ->
      unavailable(
        fit.session <> ": this daemon has no " <> fit.profile <> " profile",
      )
    Error(_) ->
      list.try_map(mapped, fn(pair) {
        let #(session, profile) = pair
        case
          list.any(wants, fn(want) { want.0 == session && want.1 == profile }),
          configuration.named(home, profile)
        {
          True, Ok(provider) ->
            Ok(#(session, profile, types.protocol_name(provider.protocol)))
          _, _ ->
            unavailable(
              session <> ": not checked to run on " <> profile <> " here",
            )
        }
      })
  }
}

/// `DELETE /transfers/{id}/import`: cancels an import that is not live yet,
/// removing what it applied; 202 with the status to poll.
pub fn cancel(
  config: registry.Config,
  registry: Subject(registry.Message),
  id: String,
) -> response.Response(mist.ResponseData) {
  answer({
    use host <- result.try(host(registry))
    transfers.cancel(
      runtime.ledger(host),
      config.home,
      adapters(host),
      id,
      registry.adopt(registry, _),
    )
    |> result.map(status_with(config, 202, _))
    |> result.map_error(failure)
  })
}

fn position(
  index: String,
  req: request.Request(BitArray),
) -> Result(#(Int, Int), sdk_http_api.Failure) {
  use parameters <- result.try(sdk_http_api.parameters(req, ["offset"]))
  use offset <- result.try(case list.key_find(parameters, "offset") {
    Error(_) -> Ok(0)
    Ok(text) ->
      int.parse(text)
      |> result.replace_error(sdk_http_api.invalid("offset must be an integer"))
  })
  case int.parse(index) {
    Ok(index) if index >= 0 && offset >= 0 -> Ok(#(index, offset))
    _ -> Error(sdk_http_api.invalid("segment and offset must be non-negative"))
  }
}

fn status(
  config: registry.Config,
  status: transfers.Status,
) -> response.Response(mist.ResponseData) {
  status_with(config, 200, status)
}

fn status_with(
  config: registry.Config,
  code: Int,
  status: transfers.Status,
) -> response.Response(mist.ResponseData) {
  sdk_http_api.reply(
    code,
    json.object([
      #("state", json.string(transfers.state_name(status.state))),
      #("bytes", json.int(status.bytes)),
      #("received", json.array(status.received, json.int)),
      #(
        "rows",
        json.object([
          #("done", json.int(status.rows)),
          #("total", json.int(status.rows_total)),
        ]),
      ),
      #("session_id", json.string(status.session)),
      #("home", json.string(config.home)),
      #("lost", json.array(status.lost, json.string)),
      #(
        "error",
        json.nullable(status.error, fn(refusal) {
          json.object([
            #("code", json.string(refusal.code)),
            #("detail", json.string(refusal.detail)),
          ])
        }),
      ),
    ]),
  )
}
