//// Honcho enrollment belongs to the local daemon. A move keeps the remote
//// history and starts without a delivery grant on the receiving daemon.

import albedo_ext_honcho/ledger
import albedo_ext_honcho/operator
import albedo_ext_honcho/transfer
import albedo_ext_honcho/worker
import albedo_sdk/extension
import albedo_sdk/storage
import albedo_sdk/supervisor_owner
import gleam/option.{None, Some}
import gleam/otp/static_supervisor as supervisor
import gleam/otp/supervision
import gleam/result
import gleam/string

pub const tables = ledger.tables

pub fn initialise(db: storage.Storage) -> Result(Nil, String) {
  ledger.initialise(db)
}

pub fn plugins() -> List(extension.Plugin) {
  [
    operator.commands(),
    operator.clients(),
    extension.StartupPlugin(start),
    extension.CleanPlugin(ledger.forget),
    extension.FollowPlugin(ledger.follow),
    extension.TransferPlugin(transfer.adapter()),
  ]
}

fn start(host: extension.Startup) -> Result(List(extension.Started), String) {
  let manager = worker.new()
  use _ <- result.map(
    supervisor_owner.start(
      storage.owner(host.storage),
      fn() {
        supervisor.new(supervisor.OneForOne)
        |> supervisor.add(
          supervision.worker(fn() { worker.start(manager, host.storage) })
          |> supervision.timeout(0),
        )
        |> supervisor.start
        |> result.map(fn(started) { started.pid })
        |> result.map_error(string.inspect)
      },
      fn(stop) { storage.stop_before_close(host.storage, stop) },
    ),
  )
  [
    operator.service(manager),
    extension.StartedManaged(fn(prep) {
      let opening = ledger.opening(prep.storage, prep.session)
      let session = prep.session
      let observe = fn(session: extension.Session, event) {
        case event {
          extension.TurnStarted(_) | extension.TurnEnded(_) ->
            worker.send(manager, worker.Wake(session.id))
          _ -> Nil
        }
      }
      let published = case opening {
        Ok(o) ->
          Some(fn(db) {
            use _ <- result.map(ledger.bind(db, session, o, False))
            worker.send(manager, worker.Wake(session))
          })
        Error(_) -> None
      }
      Ok(extension.Managed(..extension.empty(), observe:, published:))
    }),
  ]
}
