//// ACP transitions serialized by the session actor, independent of HTTP.

import albedo/daemon/acp
import albedo/daemon/acp_attachments
import albedo/daemon/conversation
import albedo/daemon/refusal.{type Refusal}
import albedo/harness/sdk/editor_mcp
import albedo/harness/sdk/history
import albedo/harness/sdk/storage
import albedo/harness/sdk/store
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result

pub type Candidate {
  Candidate(
    servers: List(editor_mcp.McpServer),
    catalogues: acp_attachments.Catalogues,
    identities: String,
  )
}

pub type Failure {
  Busy
  AttachmentChanged
  Storage(String)
  Uncertain
  ReloadFailed(String)
}

/// Fingerprinting may read the key from disk and runs before actor publication.
pub fn candidate(
  home: String,
  servers: List(editor_mcp.McpServer),
  catalogues: acp_attachments.Catalogues,
) -> Result(Candidate, String) {
  acp.identities(home, servers)
  |> result.map(fn(identities) {
    Candidate(
      servers,
      catalogues,
      acp.encode_identities(identities) |> json.to_string,
    )
  })
}

/// Called only inside the idle session actor. Publication waits for a definite
/// outcome before releasing that boundary. Rejection or callee death restores
/// the previous durable requirement; a live callee cannot install it later.
pub fn publish(
  ledger: store.Store,
  id: String,
  digest: acp.Digest,
  generation: Int,
  candidate: Candidate,
) -> Result(Nil, Failure) {
  use previous <- result.try(
    history.acp_marker(storage.host(ledger), id) |> result.map_error(Storage),
  )
  use previous <- result.try(case previous {
    Some(value) -> Ok(value)
    None -> Error(AttachmentChanged)
  })
  use _ <- result.try(
    conversation.set_acp_identities(ledger, id, candidate.identities)
    |> result.map_error(Storage),
  )
  case
    acp_attachments.publish(
      id,
      digest,
      generation,
      candidate.servers,
      candidate.catalogues,
    )
  {
    Ok(Ok(_)) -> Ok(Nil)
    _ -> {
      use _ <- result.try(
        conversation.set_acp_identities(ledger, id, previous)
        |> result.map_error(Storage),
      )
      Error(AttachmentChanged)
    }
  }
}

/// ACP turns require their editor overlay, not a live writer attachment.
pub fn ready(
  ledger: store.Store,
  id: String,
  enabled: Bool,
) -> Result(Nil, Refusal) {
  use marker <- result.try(
    history.acp_marker(storage.host(ledger), id) |> refusal.storage,
  )
  case marker, enabled {
    None, _ | _, False -> Ok(Nil)
    Some(identities), True -> {
      let #(view, overlay) = acp_attachments.read(id)
      case view.readiness, overlay {
        acp_attachments.ReattachRequired, _ ->
          Error(refusal.OverlayReattachRequired)
        _, None if identities != "[]" -> Error(refusal.OverlayReattachRequired)
        acp_attachments.ReloadPending, _ -> Error(refusal.OverlayReloadFailed)
        acp_attachments.Ready, _ -> Ok(Nil)
      }
    }
  }
}

/// Resolve an ACP session's editor overlay when its extension is enabled.
pub fn resolve_overlay(
  marker: Option(String),
  id: String,
  enabled: Bool,
) -> Result(Option(acp_attachments.Overlay), Refusal) {
  case enabled {
    False -> Ok(None)
    True -> {
      case marker {
        None -> Ok(None)
        Some(identities) ->
          case acp_attachments.read(id).1 {
            None if identities != "[]" -> Error(refusal.OverlayReattachRequired)
            overlay -> Ok(overlay)
          }
      }
    }
  }
}

/// Called at the session actor's cancellation transition, after any queue delay.
/// Operator-wide stop is a separate operation and does not use this check.
pub fn authorize_cancellation(
  ledger: store.Store,
  id: String,
  token: Option(acp.Digest),
) -> Result(Nil, Refusal) {
  use marker <- result.try(
    history.acp_marker(storage.host(ledger), id) |> refusal.storage,
  )
  case marker, token {
    None, _ -> Ok(Nil)
    Some(_), Some(digest) ->
      case acp_attachments.holds(id, digest) {
        True -> Ok(Nil)
        False -> Error(refusal.AttachmentLost)
      }
    _, _ -> Error(refusal.AttachmentLost)
  }
}
