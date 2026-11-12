//// Resolve an editor overlay for preparation without exposing lease state.
//// Authorization and stale-catalogue rejection remain daemon-owned.

import albedo/daemon/acp_attachments
import albedo/daemon/acp_session
import albedo/daemon/conversation
import albedo/daemon/store
import albedo/harness/sdk/editor_mcp
import gleam/bool
import gleam/dict
import gleam/option.{type Option, None, Some}
import gleam/result

/// Resolve this session's authorized editor MCP overlay, or `None` when absent.
/// Catalogue lookup and save callbacks retain the captured revision, so an old
/// preparation cannot publish into a newer catalogue. Resolution allocates no
/// MCP client. Marker and authorization failures propagate as errors.
pub fn resolve(
  ledger: store.Store,
  session: String,
) -> Result(Option(editor_mcp.Overlay), String) {
  use marker <- result.try(conversation.acp_marker(ledger, session))
  use <- bool.guard(option.is_none(marker), Ok(None))
  use overlay <- result.map(acp_session.resolve_overlay(marker, session, True))
  case overlay {
    None -> None
    Some(overlay) -> {
      let revision = overlay.revision
      let catalogues = overlay.catalogues
      Some(
        editor_mcp.Overlay(
          servers: overlay.servers,
          lookup: fn(server, fingerprint) {
            dict.get(catalogues, #(server, fingerprint)) |> option.from_result
          },
          save: fn(server, fingerprint, catalogue) {
            acp_attachments.save_catalogue(
              session,
              revision,
              server,
              fingerprint,
              catalogue,
            )
          },
        ),
      )
    }
  }
}
