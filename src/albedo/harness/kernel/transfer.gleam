//// Saved cells and durable kernel outcomes move with a session. Live kernel
//// links and stages are excluded and stay on this daemon.
////
//// The adapter is core's, listed by `daemon/transfer.adapters` after the core
//// adapter. Its owner name stays `python` and its table versions stay as the
//// python extension declared them, because both are on the wire: a peer of any
//// version stages and checks these segments under that owner.

import albedo/transfer.{Excluded, Table}

const scope = "session IN (SELECT id FROM transfer_scope)"

const scoped_kernels =
  "kernel IN (SELECT kernel FROM kernel_links WHERE session IN (SELECT id FROM transfer_scope) UNION SELECT kernel FROM kernel_stages WHERE session IN (SELECT id FROM transfer_scope) UNION SELECT kernel FROM kernel_outbox WHERE session IN (SELECT id FROM transfer_scope) UNION SELECT kernel FROM kernel_orphans WHERE session IN (SELECT id FROM transfer_scope))"

/// The images the cells' outcomes name move with the export's own image
/// collection, which core runs, since the kernel journal is core's.
/// Outbox frames and call replies are exported for diagnostics and staged
/// only; the target never resends or replays them. Their `seq` and
/// `reply_seq` count frames of one kernel, whose id is unique, so nothing
/// shifts.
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
