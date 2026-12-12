//// The proxy keeps no session rows: its saved turns belong to whichever
//// client echoes their tokens, and its files to the provider account that
//// holds them, not to a session that could move.

import albedo_sdk/transfer.{Excluded}

pub fn adapter() -> transfer.Adapter {
  transfer.declare("proxy", [], [
    Excluded(
      "proxy_turns",
      "daemon-wide replay state keyed by call-id tokens, not by session",
    ),
    Excluded(
      "proxy_files",
      "records of files a provider account holds, not session state",
    ),
  ])
}
