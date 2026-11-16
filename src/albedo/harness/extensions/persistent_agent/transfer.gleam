//// persistent-agent's memories live in the LCM graph, which `lcm-memory`
//// moves; its failed-merge records stay behind.

import albedo/harness/sdk/transfer.{Excluded}

pub fn adapter() -> transfer.Adapter {
  transfer.declare("persistent-agent", [], [
    Excluded(
      "persistent_agent_failed_merge",
      "merge backoff keyed by this daemon's node ids",
    ),
  ])
}
