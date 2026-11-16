import albedo/harness/sdk/transfer.{Excluded}

pub fn adapter() -> transfer.Adapter {
  transfer.declare("antigravity", [], [
    Excluded(
      "antigravity_request_state",
      "Daemon-local request identity: a moved session starts a fresh trajectory rather than copying a counter the source may still advance.",
    ),
  ])
}
