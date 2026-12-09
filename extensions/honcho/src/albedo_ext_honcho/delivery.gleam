//// Honcho enrollment belongs to the local daemon. A move keeps the remote
//// history and starts without a delivery grant on the receiving daemon.

import albedo_ext_honcho/client
import albedo_ext_honcho/config
import albedo_ext_honcho/discord
import albedo_ext_honcho/ledger
import albedo_ext_honcho/operator
import albedo_ext_honcho/transfer
import albedo_ext_honcho/worker
import albedo_process/within
import albedo_sdk/extension
import albedo_sdk/history
import albedo_sdk/hook
import albedo_sdk/network_context
import albedo_sdk/selection
import albedo_sdk/storage
import albedo_sdk/supervisor_owner
import gleam/bool
import gleam/option.{None, Some}
import gleam/otp/static_supervisor as supervisor
import gleam/otp/supervision
import gleam/result
import gleam/string

pub const tables = ledger.tables

pub fn initialise(db: storage.Storage) -> Result(Nil, String) {
  ledger.initialise(db)
}

/// A bot can attach or an enrollment can change during a private lookup.
/// Check the same binding before sending and before returning the answer.
pub fn owner_query(
  access: ledger.Access,
  session: String,
  lookup: fn(config.Destination, String, fn() -> Result(Nil, String)) ->
    Result(String, client.Failure),
) -> Result(String, String) {
  use row <- result.try(ledger.current(access, session))
  let check = fn() {
    use current <- result.try(ledger.current(access, session))
    case
      current.remote == row.remote && current.grant_token == row.grant_token
    {
      True -> Ok(Nil)
      False -> Error("Honcho enrollment changed during the request")
    }
  }
  use answer <- result.try(
    lookup(ledger.dest(row), row.remote, check)
    |> result.map_error(client.describe),
  )
  use _ <- result.map(check())
  answer
}

pub fn plugins() -> List(extension.Plugin) {
  [
    operator.commands(),
    operator.clients(),
    extension.FollowPlugin(ledger.follow),
    extension.TransferPlugin(transfer.adapter()),
  ]
}

pub fn start(
  host: extension.Startup,
  manager: worker.Manager,
  attachment: ledger.Lookup,
  allowed: discord.Allowed,
  reply: discord.Reply,
  recall: fn(hook.Context, hook.Event) -> hook.Verdict,
) -> Result(List(extension.Started), String) {
  use _ <- result.map(
    supervisor_owner.start(
      storage.owner(host.storage),
      fn() {
        supervisor.new(supervisor.OneForOne)
        |> supervisor.restart_tolerance(intensity: 10, period: 60)
        |> supervisor.add(
          supervision.worker(fn() {
            worker.start(
              manager,
              ledger.Access(host.storage, attachment),
              allowed,
              reply,
            )
          })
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
    operator.service(manager, attachment),
    extension.StartedManaged(fn(prep) {
      let session = prep.session
      let upper = case history.snapshot(prep.storage, session) {
        Ok(snapshot) -> Some(snapshot.upper)
        Error(_) -> None
      }
      let observe = fn(session: extension.Session, event) {
        case event {
          extension.TurnStarted(_) | extension.TurnEnded(_) ->
            worker.send(manager, worker.Wake(session.id))
          _ -> Nil
        }
      }
      let published =
        Some(fn(db) {
          publish_enrollment(db, session, upper, attachment, manager)
        })
      Ok(
        extension.Managed(
          ..extension.empty(),
          observe:,
          hook: Some(fn(ctx, event) { recall_on_prompt(recall, ctx, event) }),
          inner_hook_calls: Some([]),
          published:,
        ),
      )
    }),
  ]
}

fn publish_enrollment(
  db: storage.Storage,
  session: String,
  upper: option.Option(Int),
  attachment: ledger.Lookup,
  manager: worker.Manager,
) -> Result(Nil, String) {
  use <- bool.guard(!selection.deliverable(db, session, "honcho"), Ok(Nil))
  let access = ledger.Access(db, attachment)
  let open = case upper {
    Some(u) -> ledger.opening_at(access, session, u)
    None -> ledger.opening(access, session)
  }
  case open {
    Ok(o) -> {
      use _ <- result.map(ledger.bind(access, session, o, False))
      worker.send(manager, worker.Wake(session))
    }
    Error(_) -> Ok(Nil)
  }
}

fn recall_on_prompt(
  recall: fn(hook.Context, hook.Event) -> hook.Verdict,
  context: hook.Context,
  event: hook.Event,
) -> hook.Verdict {
  case event {
    hook.Prompted(_, Some(_)) ->
      within.run(2000, network_context.carried(fn() { recall(context, event) }))
      |> result.unwrap(hook.proceed)
    _ -> hook.proceed
  }
}
