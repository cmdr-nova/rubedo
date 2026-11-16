//// The editor overlay a session preparation resolves. A session without an
//// ACP marker returns before any ACP session module loads, so ordinary turns
//// leave the ACP stack unloaded. Authorization and stale-catalogue rejection
//// remain with `acp_session` and `acp_attachments`.

import albedo/daemon/acp_attachments
import albedo/daemon/acp_session
import albedo/daemon/refusal
import albedo/harness/sdk/editor_mcp
import albedo/harness/sdk/history
import albedo/harness/sdk/storage
import albedo/harness/sdk/store
import gleam/bool
import gleam/dict
import gleam/option.{type Option, None, Some}
import gleam/result

/// Resolve this session's authorized editor MCP overlay, or `None` when
/// absent. Catalogue lookup and save callbacks retain the captured revision,
/// so an old preparation cannot publish into a newer catalogue. Resolution
/// allocates no MCP client. Marker and authorization failures propagate as
/// errors. Preparation reaches this through
/// `extension.Preparation.editor_overlay`.
pub fn resolve(
  ledger: store.Store,
  session: String,
) -> Result(Option(editor_mcp.Overlay), String) {
  use marker <- result.try(history.acp_marker(storage.host(ledger), session))
  use <- bool.guard(option.is_none(marker), Ok(None))
  use overlay <- result.map(
    acp_session.resolve_overlay(marker, session, True)
    |> result.map_error(refusal.explain),
  )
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
