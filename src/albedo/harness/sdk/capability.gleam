//// The host capabilities an extension may use. A capability is a field of a
//// context the host hands an extension that carries authority beyond the
//// extension's own session data: posting to sessions, controlling them,
//// reaching other daemons, or calling other extensions' providers. An
//// extension declares the capabilities it uses in the `uses` field of its
//// `extension.Extension`, written as a `pub const uses` in its directory, and
//// the host passes a denying stand-in for every one it does not declare
//// (robot-docs/extensions.md, "Extension capabilities").
////
//// Plain data, such as the session ID, the workspace, the daemon home, and
//// the storage handle, is not a capability. The host always passes it.

import albedo/harness/sdk/log
import albedo/harness/sdk/memo
import gleam/dynamic/decode

/// A capability, with the context fields that carry it. The host gate in
/// `sdk/extension` and the `albedo_extension_capability` lint rule in
/// `tools/lint` both follow this mapping, so change all three together.
pub type Capability {
  /// `inbox` on `Setup`, `Startup`, `Daemon`, and `host.Context`: post input
  /// to any session.
  Inbox
  /// `letters` on `Preparation` and `host.Context`, and
  /// `host.Context.send_mail`: read agents' open requests and send letters.
  Mail
  /// `control` on `Daemon` and `host.Context`: spawn, start, stop, switch,
  /// and close sessions through the coordinator.
  SessionControl
  /// `session_state` on `Daemon` and `host.Context`: run state operations on
  /// a session through its actor.
  SessionState
  /// `Daemon.sessions`: list every session's metadata.
  Sessions
  /// `host.Context.correspondents`, `host.Context.ask_moved`, and
  /// `Daemon.tell_refused` and `Daemon.hook_gone`: find and reach sessions on
  /// other daemons, and answer for sessions that moved there.
  Remote
  /// `intake_port` on `Daemon` and `Preparation`, and the transfer
  /// `BindingsContext.intake_url`: the webhook intake listener's address.
  Intake
  /// `host.Context.read_shell_output`: the session's captured user-command
  /// output.
  ShellOutput
  /// `Daemon.upstream`: resolve a saved profile's upstream and send requests
  /// on it.
  Upstream
  /// `Daemon.models` and `Daemon.efforts`: the catalogs' model ids and a
  /// profile's reasoning efforts.
  Models
  /// `searches`, `worktrees`, `imagegens`, and `followers` on `host.Context`,
  /// and `Daemon.searches`: other extensions' providers.
  Providers
  /// `invalidate` on `Startup` and `Daemon`: announce changes to clients.
  Invalidate
  /// `Preparation.editor_overlay`: resolve the session's editor MCP overlay.
  EditorOverlay
}

/// The capability's name in messages and documentation.
pub fn name(capability: Capability) -> String {
  case capability {
    Inbox -> "inbox"
    Mail -> "mail"
    SessionControl -> "session_control"
    SessionState -> "session_state"
    Sessions -> "sessions"
    Remote -> "remote"
    Intake -> "intake"
    ShellOutput -> "shell_output"
    Upstream -> "upstream"
    Models -> "models"
    Providers -> "providers"
    Invalidate -> "invalidate"
    EditorOverlay -> "editor_overlay"
  }
}

/// How long a logged denial stays quiet for the same extension and
/// capability.
const quiet_ms = 3_600_000

/// The error a denied capability's operation answers for `extension`. The
/// first denial of each extension and capability within an hour is logged
/// as a warning.
pub fn refusal(extension: String, capability: Capability) -> String {
  let message = extension <> " does not declare " <> name(capability)
  let key = extension <> "/" <> name(capability)
  case memo.get(logged(), key) {
    Ok(_) -> Nil
    Error(Nil) -> {
      memo.put_for(logged(), key, True, for: quiet_ms)
      log.warning(
        "extension "
        <> message
        <> " in its `uses`; the host denied the call (robot-docs/extensions.md)",
      )
    }
  }
  message
}

fn logged() -> memo.Memo(Bool) {
  memo.new("albedo/harness/sdk/capability/denials", decode.bool)
}
