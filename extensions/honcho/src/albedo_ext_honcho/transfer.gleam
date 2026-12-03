import albedo_ext_honcho/ledger
import albedo_sdk/transfer
import gleam/list
import gleam/result

const local = "Destination bindings and delivery records belong to their daemon"

pub fn adapter() -> transfer.Adapter {
  let declared =
    transfer.declare("honcho", [], [
      transfer.Excluded("honcho_bindings", local),
      transfer.Excluded("honcho_discord_jobs", local),
      transfer.Excluded("honcho_owner_epochs", local),
      transfer.Excluded("honcho_outbox", local),
      transfer.Excluded("honcho_boundaries", local),
      transfer.Excluded("honcho_receipts", local),
      transfer.Excluded("honcho_forks", local),
      transfer.Excluded("honcho_fork_runs", local),
    ])
  transfer.Adapter(..declared, activate: fn(context: transfer.Activation, conn) {
    list.try_each(context.sessions, ledger.imported(conn, _))
    |> result.replace([])
  })
}
