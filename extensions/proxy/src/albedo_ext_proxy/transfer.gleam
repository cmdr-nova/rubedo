//// Clients resume proxy turns by token and response chains by response ID.
//// Provider accounts own uploaded files. All three stay with the daemon
//// when a session moves.

import albedo_sdk/transfer.{Excluded}

pub fn adapter() -> transfer.Adapter {
  transfer.declare("proxy", [], [
    Excluded(
      "proxy_turns",
      "daemon-wide replay state keyed by call-id tokens, not by session",
    ),
    Excluded(
      "proxy_responses",
      "daemon-wide response chains keyed by response ID",
    ),
    Excluded(
      "proxy_files",
      "records of files a provider account holds, not session state",
    ),
  ])
}
