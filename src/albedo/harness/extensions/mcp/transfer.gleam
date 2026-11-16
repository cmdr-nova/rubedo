//// MCP catalogues are a daemon-wide cache keyed by server name.

import albedo/harness/sdk/transfer.{Excluded}

pub fn adapter() -> transfer.Adapter {
  transfer.declare("mcp", [], [
    Excluded("mcp_catalogues", "daemon-wide cache keyed by server, refetched"),
  ])
}
