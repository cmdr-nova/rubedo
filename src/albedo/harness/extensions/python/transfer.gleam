//// Saved cells and durable kernel outcomes; live kernel transport stays here.

import albedo/transfer.{Excluded, Table}

const scope = "session IN (SELECT id FROM transfer_scope)"

const scoped_kernels =
  "kernel IN (SELECT kernel FROM kernel_links WHERE session IN (SELECT id FROM transfer_scope) UNION SELECT kernel FROM kernel_stages WHERE session IN (SELECT id FROM transfer_scope) UNION SELECT kernel FROM kernel_outbox WHERE session IN (SELECT id FROM transfer_scope) UNION SELECT kernel FROM kernel_orphans WHERE session IN (SELECT id FROM transfer_scope))"

/// Outbox frames and call replies are exported for diagnostics and staged
/// only; the target never resends or replays them.
pub fn adapter() -> transfer.Adapter {
  transfer.declare(
    "python",
    [
      Table("cells", 1, scope, ["sessions"]),
      Table(
        "cell_traces",
        1,
        "id IN (SELECT id FROM cells WHERE session IN (SELECT id FROM transfer_scope))",
        ["cells"],
      ),
      Table("kernel_outbox", 1, scope, ["sessions"]),
      Table("kernel_calls", 1, scoped_kernels, []),
      Table("kernel_lost", 1, scope, ["sessions"]),
    ],
    [
      Excluded("kernel_links", "live kernel pid, token and run directory"),
      Excluded("kernel_stages", "a kernel booting on the source host"),
      Excluded("kernel_orphans", "source-host processes awaiting reaping"),
    ],
  )
}
