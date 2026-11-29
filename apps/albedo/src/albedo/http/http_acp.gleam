//// ACP attachments over HTTP, and the ownership rule they impose: an ACP
//// session takes input only from the connection that holds its attachment.
//// Its holder may also compact that session; other clients cannot change how
//// it executes. Reads, stops, and deletion stay open to every client.
//// See robot-docs/acp.md.

import albedo/acp/acp
import albedo/acp/acp_attachments
import albedo/acp/acp_session
import albedo/composition/extensions
import albedo/http/http_api
import albedo/http/http_wire
import albedo/refusal
import albedo/runtime
import albedo/session
import albedo/session/registry.{type Config, type Message}
import albedo/session/session_activity
import albedo/session/session_lookup
import albedo/storage/operations
import albedo/workspace/locations
import albedo_sdk/editor_mcp
import albedo_sdk/extension
import albedo_sdk/history
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/location
import albedo_sdk/storage
import albedo_sdk/store
import gleam/bytes_tree
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import mist

fn owned() -> sdk_http_api.Failure {
  sdk_http_api.Failure(
    409,
    "acp_owned",
    "an editor owns this session over ACP; it can be read, stopped, or deleted here",
  )
}

fn not_acp() -> sdk_http_api.Failure {
  sdk_http_api.Failure(
    409,
    "not_acp_session",
    "this session was not created over ACP",
  )
}

fn lost() -> sdk_http_api.Failure {
  sdk_http_api.Failure(
    409,
    "attachment_lost",
    "this connection no longer holds the session's attachment",
  )
}

fn ledger(
  registry: Subject(Message),
) -> Result(store.Store, sdk_http_api.Failure) {
  registry.host(registry)
  |> result.map(runtime.ledger)
  |> result.map_error(refusal.failure)
}

/// Refuse a change to how an ACP session executes.
pub fn guard(
  registry: Subject(Message),
  id: String,
) -> Result(Nil, sdk_http_api.Failure) {
  use ledger <- result.try(ledger(registry))
  case history.acp_marker(storage.host(ledger), id) {
    Ok(Some(_)) -> Error(owned())
    Ok(None) -> Ok(Nil)
    Error(reason) -> Error(refusal.unavailable(reason))
  }
}

/// A change the editor that holds an ACP session may make, such as
/// compaction or fast mode. Other clients keep the ordinary ownership refusal,
/// and a token that no longer holds the attachment is refused as lost.
pub fn guard_unless_holder(
  registry: Subject(Message),
  id: String,
  req: request.Request(a),
) -> Result(Nil, sdk_http_api.Failure) {
  use ledger <- result.try(ledger(registry))
  case history.acp_marker(storage.host(ledger), id) {
    Ok(Some(_)) -> {
      use token <- result.try(http_api.attachment_token(req))
      case token {
        Some(digest) ->
          case acp_attachments.holds(id, digest) {
            True -> Ok(Nil)
            False -> Error(lost())
          }
        None -> Error(owned())
      }
    }
    Ok(None) -> Ok(Nil)
    Error(reason) -> Error(refusal.unavailable(reason))
  }
}

/// Input to an ACP session must be an ACP prompt from the attachment's
/// holder; an ACP prompt to any other session is refused.
pub fn guard_input(
  marker: Option(String),
  id: String,
  input: http_api.Input,
  token: Option(acp.Digest),
) -> Result(Nil, sdk_http_api.Failure) {
  case marker, input, token {
    None, http_api.AcpPromptInput(..), _ -> Error(not_acp())
    None, _, _ -> Ok(Nil)
    Some(_), http_api.AcpPromptInput(..), Some(digest) ->
      case acp_attachments.holds(id, digest) {
        True -> Ok(Nil)
        False -> Error(lost())
      }
    Some(_), _, _ -> Error(owned())
  }
}

/// A full, read-only snapshot of the checklist ACP exposes as its plan.
pub fn plan(
  registry: Subject(Message),
  id: String,
  req: request.Request(a),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(sdk_http_api.parameters(req, []))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    let ledger = runtime.ledger(host)
    use marker <- result.try(
      history.acp_marker(storage.host(ledger), id)
      |> result.map_error(refusal.unavailable),
    )
    use _ <- result.try(case marker {
      Some(_) -> Ok(Nil)
      None -> Error(not_acp())
    })
    use entries <- result.try(
      extensions.acp_plan(runtime.installed(host), ledger, id)
      |> result.map_error(refusal.unavailable),
    )
    Ok(sdk_http_api.reply(
      200,
      json.object([#("items", json.preprocessed_array(entries))]),
    ))
  }
  http_api.answer(outcome)
}

/// The `acp` member of a session representation, present only for ACP
/// sessions.
pub fn state_field(id: String) -> List(#(String, json.Json)) {
  [#("acp", state(id))]
}

fn state(id: String) -> json.Json {
  let #(view, _) = acp_attachments.read(id)
  json.object([
    #(
      "attachment",
      json.string(case view.attached {
        True -> "attached"
        False -> "detached"
      }),
    ),
  ])
}

/// Remove an attachment this request created when installing it failed, so
/// a failed attach leaves no writer behind. A reattach keeps the attachment
/// the connection already held. A published overlay stays: it is
/// consistent on its own, as after a release. Internal: public for
/// acp_attachments_test.
@internal
pub fn abandon_on_error(
  outcome: Result(a, sdk_http_api.Failure),
  id: String,
  digest: acp.Digest,
  created: Bool,
) -> Result(a, sdk_http_api.Failure) {
  case outcome, created {
    Error(_), True -> {
      let _ = acp_attachments.release(id, digest)
      outcome
    }
    _, _ -> outcome
  }
}

fn lease_json(lease: acp_attachments.Lease) -> json.Json {
  json.object([
    #("heartbeat_ms", json.int(lease.heartbeat_ms)),
    #("lease_ms", json.int(lease.lease_ms)),
  ])
}

/// The identities an ACP session requires, or the reason it cannot be
/// attached.
fn marked(
  ledger: store.Store,
  id: String,
) -> Result(String, sdk_http_api.Failure) {
  case history.acp_marker(storage.host(ledger), id) {
    Ok(Some(identities)) -> Ok(identities)
    Ok(None) ->
      case session_lookup.info(storage.host(ledger), id) {
        Ok(_) -> Error(not_acp())
        Error(reason) -> Error(refusal.failure(reason))
      }
    Error(reason) -> Error(refusal.unavailable(reason))
  }
}

/// Install the attachment and overlay a creation request asked for, before
/// the session first prepares. A recovered creation never reinstalls them.
pub fn install_created(
  ledger: store.Store,
  id: String,
  digest: acp.Digest,
  servers: List(editor_mcp.McpServer),
  catalogues: acp_attachments.Catalogues,
) -> Result(Nil, sdk_http_api.Failure) {
  use #(_, generation) <- result.try(take_attachment(ledger, id, digest))
  case servers {
    [] -> Ok(Nil)
    _ ->
      case
        acp_attachments.publish(id, digest, generation, servers, catalogues)
      {
        Ok(Ok(_)) -> Ok(Nil)
        _ -> Error(overlay_failed("the overlay could not be installed"))
      }
  }
  |> result.map(fn(_) { acp_attachments.reloaded(id) })
  |> abandon_on_error(id, digest, True)
}

fn take_attachment(
  ledger: store.Store,
  id: String,
  digest: acp.Digest,
) -> Result(#(acp_attachments.Lease, Int), sdk_http_api.Failure) {
  case acp_attachments.attach(ledger, id, digest) {
    Ok(Ok(attached)) -> Ok(attached)
    Ok(Error(acp_attachments.AttachmentHeld)) -> Error(held())
    Ok(Error(acp_attachments.SessionUnavailable(reason))) ->
      Error(refusal.failure(reason))
    Error(reason) ->
      Error(sdk_http_api.Failure(503, "daemon_unavailable", reason))
  }
}

fn overlay_failed(detail: String) -> sdk_http_api.Failure {
  sdk_http_api.Failure(409, "mcp_overlay_failed", detail)
}

/// Resolve the editor servers against the installed MCP settings contribution.
pub fn resolve_servers(
  installed: List(extension.Extension),
  servers: List(editor_mcp.McpServer),
) -> Result(List(editor_mcp.McpServer), sdk_http_api.Failure) {
  use configured <- result.try(
    case extension.mcp_servers(installed) {
      Some(configured) -> configured.names()
      None -> Ok([])
    }
    |> result.map_error(sdk_http_api.Failure(503, "daemon_unavailable", _)),
  )
  acp.resolve_servers(servers, configured)
  |> result.map_error(fn(rejection) {
    case rejection {
      acp.Invalid(detail) -> sdk_http_api.invalid(detail)
      acp.Conflict(detail) ->
        sdk_http_api.Failure(409, "mcp_overlay_conflict", detail)
    }
  })
}

/// Start each effective server once before publishing the overlay.
pub fn probe_overlay(
  installed: List(extension.Extension),
  servers: List(editor_mcp.McpServer),
  workspace: String,
) -> Result(acp_attachments.Catalogues, sdk_http_api.Failure) {
  case servers {
    [] -> Ok([])
    _ ->
      case extension.editor_mcp_probe(installed) {
        Some(probe) -> probe(servers, workspace)
        None -> Error("no installed extension starts editor MCP servers")
      }
      |> result.map_error(overlay_failed)
  }
}

fn held() -> sdk_http_api.Failure {
  sdk_http_api.Failure(
    409,
    "attachment_held",
    "another connection holds this session's attachment",
  )
}

pub fn attach(
  config: Config,
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use digest <- result.try(http_api.require_attachment_token(req))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    let ledger = runtime.ledger(host)
    use identities <- result.try(marked(ledger, id))
    use attach <- result.try(http_api.acp_attach(req))
    use info <- result.try(
      session_lookup.info(storage.host(ledger), id)
      |> result.map_error(refusal.failure),
    )
    use _ <- result.try(
      case
        locations.workspace(attach.workspace)
        |> result.map(location.to_string)
      {
        Ok(workspace) if workspace == info.cwd -> Ok(Nil)
        _ ->
          Error(sdk_http_api.Failure(
            409,
            "workspace_mismatch",
            "the workspace is not this session's workspace",
          ))
      },
    )
    use worker <- result.try(
      registry.lookup(registry, id) |> result.map_error(refusal.failure),
    )
    let #(view, installed) = acp_attachments.read(id)
    use _ <- result.try(
      case view.attached && !acp_attachments.holds(id, digest) {
        True -> Error(held())
        False -> Ok(Nil)
      },
    )
    let extensions = runtime.installed(host)
    use servers <- result.try(resolve_servers(extensions, attach.servers))
    // A missing overlay (lost in a restart) counts as a change, so the
    // editor's servers come back with this attach.
    let changed = case installed {
      Some(overlay) -> !acp.same_overlay(overlay.servers, servers)
      None -> identities != "[]" || servers != []
    }
    use catalogues <- result.try(case changed {
      False -> Ok([])
      True -> {
        use capture <- result.try(
          session.capture(worker) |> result.map_error(refusal.failure),
        )
        case capture.status.run_id, capture.status.phase {
          None, session_activity.Idle ->
            probe_overlay(extensions, servers, info.cwd)
          _, _ ->
            Error(sdk_http_api.Failure(
              409,
              "session_busy",
              "the MCP servers can change only while no turn runs",
            ))
        }
      }
    })
    use candidate <- result.try(case changed {
      False -> Ok(None)
      True ->
        acp_session.candidate(config.home, servers, catalogues)
        |> result.map(Some)
        |> result.map_error(refusal.unavailable)
    })
    let created = !acp_attachments.holds(id, digest)
    use #(lease, generation) <- result.try(take_attachment(ledger, id, digest))
    use _ <- result.try(
      publish_overlay_and_reload(worker, #(digest, generation), candidate)
      |> abandon_on_error(id, digest, created),
    )
    use capture <- result.try(
      session.capture(worker)
      |> result.map_error(refusal.failure)
      |> abandon_on_error(id, digest, created),
    )
    use active_turn <- result.try(
      active_turn(ledger, capture) |> abandon_on_error(id, digest, created),
    )
    Ok(sdk_http_api.reply(
      200,
      encode_attachment(capture, [
        #("session_id", json.string(id)),
        #("lease", lease_json(lease)),
        #("active_turn", active_turn),
      ]),
    ))
  }
  http_api.answer(outcome)
}

fn encode_attachment(
  capture: session.Capture,
  fields: List(#(String, json.Json)),
) -> json.Json {
  let pending =
    list.filter_map(capture.pending_inputs, fn(input) {
      case input.kind {
        operations.AcpPrompt -> Ok(input.id)
        _ -> Error(Nil)
      }
    })
  json.object(
    list.append(fields, [
      #("history_cutoff", json.int(capture.history_high_water)),
      #("cursor", http_wire.cursor(capture.cursor)),
      #("pending_input_ids", json.array(pending, json.string)),
      #(
        "output_boundaries",
        json.array(capture.active_output, fn(output) {
          json.object([
            #("live_id", json.string(output.message_id)),
            #("utf8_bytes", json.int(output.bytes)),
          ])
        }),
      ),
    ]),
  )
}

/// Preparation and key access finish before publication; the actor keeps the
/// idle boundary until reload settles.
fn publish_overlay_and_reload(
  worker: session.Session,
  attachment: #(acp.Digest, Int),
  candidate: Option(acp_session.Candidate),
) -> Result(Nil, sdk_http_api.Failure) {
  let #(digest, generation) = attachment
  session.publish_acp_overlay(worker, digest, generation, candidate)
  |> result.map_error(fn(failure) {
    case failure {
      acp_session.Busy ->
        sdk_http_api.Failure(
          409,
          "session_busy",
          "the MCP servers can change only while no turn runs",
        )
      acp_session.AttachmentChanged ->
        overlay_failed("the attachment changed while the overlay was prepared")
      acp_session.Storage(reason) -> refusal.unavailable(reason)
      acp_session.Uncertain ->
        sdk_http_api.Failure(
          503,
          "overlay_update_uncertain",
          "Albedo could not confirm the editor MCP server update. It may still complete.",
        )
      acp_session.ReloadFailed(reason) ->
        sdk_http_api.Failure(503, "overlay_installed_reload_failed", reason)
    }
  })
}

/// The running turn at capture, with the membership committed before it started.
fn active_turn(
  ledger: store.Store,
  capture: session.Capture,
) -> Result(json.Json, sdk_http_api.Failure) {
  case capture.status.run_id {
    None -> Ok(json.null())
    Some(run_id) -> {
      use members <- result.try(
        operations.turn_inputs(ledger, run_id)
        |> result.map_error(refusal.unavailable),
      )
      let acp_input =
        list.find_map(members, fn(member) {
          case member.1 {
            operations.AcpPrompt -> Ok(member.0)
            _ -> Error(Nil)
          }
        })
        |> option.from_result
      Ok(
        json.object([
          #("turn_id", json.string(run_id)),
          #("acp_input_id", json.nullable(acp_input, json.string)),
        ]),
      )
    }
  }
}

pub fn renew(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use digest <- result.try(http_api.require_attachment_token(req))
    use _ <- result.try(sdk_http_api.body(req, [], decode.success(Nil)))
    use ledger <- result.try(ledger(registry))
    use _ <- result.try(marked(ledger, id))
    case acp_attachments.renew(id, digest) {
      Ok(Ok(_)) ->
        Ok(
          response.new(204)
          |> response.set_body(mist.Bytes(bytes_tree.new()))
          |> response.set_header("cache-control", "no-store"),
        )
      Ok(Error(Nil)) -> Error(lost())
      Error(reason) ->
        Error(sdk_http_api.Failure(503, "daemon_unavailable", reason))
    }
  }
  http_api.answer(outcome)
}

pub fn release(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use digest <- result.try(http_api.require_attachment_token(req))
    use ledger <- result.try(ledger(registry))
    use _ <- result.try(marked(ledger, id))
    use _ <- result.try(
      acp_attachments.release(id, digest)
      |> result.map_error(sdk_http_api.Failure(503, "daemon_unavailable", _)),
    )
    Ok(
      response.new(204)
      |> response.set_body(mist.Bytes(bytes_tree.new()))
      |> response.set_header("cache-control", "no-store"),
    )
  }
  http_api.answer(outcome)
}
