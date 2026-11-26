//// One writer sends a session's oldest pending part, then yields to the
//// next mailbox message. Only the durable attempt marker crosses a crash.

import albedo_clock
import albedo_ext_honcho/client
import albedo_ext_honcho/config
import albedo_ext_honcho/discord
import albedo_ext_honcho/forks
import albedo_ext_honcho/generated/sql/discord_sql
import albedo_ext_honcho/generated/sql/ledger_sql as sql
import albedo_ext_honcho/ledger
import albedo_process/actor_call
import albedo_sdk/storage
import albedo_sqlite
import gleam/bool
import gleam/dict
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/result
import sqlight

pub opaque type Manager {
  Manager(name: process.Name(Message))
}

pub type Message {
  Start
  Wake(session: String)
  DiscordWake(session: String)
}

pub fn new() -> Manager {
  Manager(process.new_name("albedo_honcho_delivery"))
}

pub fn wake_discord(manager: Manager, session: String) -> Nil {
  send(manager, DiscordWake(session))
}

pub fn send(manager: Manager, message: Message) -> Nil {
  actor_call.try_send(process.named_subject(manager.name), message)
}

pub fn start(
  manager: Manager,
  access: ledger.Access,
  allowed: discord.Allowed,
  reply: discord.Reply,
) -> Result(actor.Started(process.Subject(Message)), actor.StartError) {
  actor.new_with_initialiser(5000, fn(self) {
    io.println_error("honcho: delivery worker started")
    process.send(self, Start)
    Ok(actor.initialised(#(self, dict.new())) |> actor.returning(self))
  })
  |> actor.named(manager.name)
  |> actor.on_message(fn(state, message) {
    let #(self, timers) = state
    let timers = case message {
      Start -> {
        let jobs =
          storage.reading(access.storage, fn(conn) {
            use owner <- result.try(sql.sessions(conn))
            use incoming <- result.map(discord_sql.sessions(conn))
            list.append(list.map(owner, Wake), list.map(incoming, DiscordWake))
          })
        case jobs {
          Ok(jobs) -> list.each(jobs, process.send(self, _))
          Error(_) -> {
            let _ = albedo_clock.send_after(self, 5000, Start)
            Nil
          }
        }
        timers
      }
      Wake(session) ->
        schedule(self, timers, message, run_owner(access, session))
      DiscordWake(session) ->
        schedule(
          self,
          timers,
          message,
          discord.step(allowed, access, session, reply)
            |> result.map(fn(step) {
              case step {
                discord.More -> More
                discord.Later(delay) -> Later(delay)
                discord.Empty -> Idle
              }
            }),
        )
    }
    actor.continue(#(self, timers))
  })
  |> actor.start
}

type Next {
  More
  Idle
  Later(ms: Int)
}

const unconfirmed = "Unconfirmed write. Checking Honcho for its receipt."

fn schedule(
  self: process.Subject(Message),
  timers: dict.Dict(Message, process.Timer),
  message: Message,
  step: Result(Next, String),
) -> dict.Dict(Message, process.Timer) {
  let timers = case dict.get(timers, message) {
    Ok(timer) -> {
      let _ = process.cancel_timer(timer)
      dict.delete(timers, message)
    }
    Error(_) -> timers
  }
  case step {
    Ok(More) -> {
      process.send(self, message)
      timers
    }
    Ok(Idle) -> timers
    _ -> {
      let delay = case step {
        Ok(Later(ms)) -> ms
        _ -> 5000
      }
      dict.insert(
        timers,
        message,
        albedo_clock.send_after(self, delay, message),
      )
    }
  }
}

fn run_owner(access: ledger.Access, session: String) -> Result(Next, String) {
  use checked <- result.try(ledger.inspection(access, session))
  case checked {
    ledger.Inactive(_) -> Ok(Idle)
    ledger.Active(row) -> run_active(access, row)
  }
}

fn run_active(
  access: ledger.Access,
  row: sql.BindingRow,
) -> Result(Next, String) {
  use <- bool.guard(row.blocked != "" && row.blocked != unconfirmed, Ok(Idle))
  let delay = row.next_attempt - albedo_clock.system_ms()
  use <- bool.guard(delay > 0, Ok(Later(delay)))
  use <- bool.lazy_guard(row.clone_requested == 0, fn() {
    run_pending(access, row)
  })
  use step <- result.try(
    ledger.with_default(access, fn(conn, enabled) {
      use <- storage.transaction(conn)
      let d = ledger.dest(row)
      use current <- result.try(ledger.current_in(
        access,
        enabled,
        conn,
        row.session,
        d,
      ))
      use step <- result.try(
        forks.prepare(conn, current, ledger.current_in(
          access,
          enabled,
          conn,
          _,
          d,
        )),
      )
      case step {
        forks.Block(reason) ->
          sql.block(conn, reason, current.session, current.grant_token)
          |> result.replace(step)
        _ -> Ok(step)
      }
    }),
  )
  case step {
    forks.Wait -> Ok(Later(2000))
    forks.Block(_) -> {
      report(row.session, "fork copy paused; see /honcho")
      Ok(Idle)
    }
    forks.Ready -> run_pending(access, row)
  }
}

fn run_pending(
  access: ledger.Access,
  row: sql.BindingRow,
) -> Result(Next, String) {
  let session = row.session
  use pending <- result.try(
    storage.reading(access.storage, sql.pending(_, session))
    |> albedo_sqlite.optional_first,
  )
  case pending {
    None ->
      ledger.capture(access, row)
      |> result.map(fn(more) {
        case more {
          True -> More
          False -> Idle
        }
      })
    Some(message) -> {
      case send_one(access, row, message) {
        Ok(_) -> Ok(More)
        Error(failure) -> {
          use next <- result.map(settle_failure(access, row, message, failure))
          case next, failure {
            Idle, _ -> report(session, "delivery paused; see /honcho")
            Later(_), client.Unknown(_)
              if message.attempted == 1 && row.blocked != unconfirmed
            -> report(session, "awaiting confirmation from Honcho")
            Later(ms), _ if row.failures == 0 && row.blocked != unconfirmed ->
              report(
                session,
                "delivery retry in " <> int.to_string(ms) <> " ms",
              )
            _, _ -> Nil
          }
          next
        }
      }
    }
  }
}

fn report(session: String, event: String) -> Nil {
  io.println_error("honcho: session " <> session <> ": " <> event)
}

/// Guard settlement with the same source identity as the request: a rewind
/// or a new binding can replace the head while the HTTP call is in flight.
fn settle_failure(
  access: ledger.Access,
  row: sql.BindingRow,
  message: sql.PendingRow,
  failure: client.Failure,
) -> Result(Next, String) {
  use conn <- storage.writing(access.storage)
  use <- storage.transaction(conn)
  use head <- result.try(
    sql.pending(conn, row.session) |> albedo_sqlite.optional_first,
  )
  case head {
    Some(head) if head.source_key == message.source_key ->
      case failure {
        client.Unknown(_) if message.attempted == 0 && head.attempted == 1 ->
          Ok(More)
        client.Unknown(_) if head.attempted == 1 -> {
          use _ <- result.map(sql.unconfirmed(
            conn,
            unconfirmed,
            albedo_clock.system_ms() + 60_000,
            row.session,
            row.grant_token,
          ))
          Later(60_000)
        }
        client.Retry(_) | client.Unknown(_) -> {
          let delay = backoff(row.failures)
          use _ <- result.map(sql.defer(
            conn,
            albedo_clock.system_ms() + delay,
            row.session,
            row.grant_token,
          ))
          Later(delay)
        }
        client.Refused(reason) | client.Absent(reason) -> {
          use current <- result.try(
            sql.binding(conn, row.session) |> albedo_sqlite.optional_first,
          )
          case current {
            Some(binding)
              if binding.clone_requested == 1
              && head.copy_remote == ""
              && head.attempted == 0
            -> Ok(More)
            _ -> block_failure(conn, row, reason)
          }
        }
      }
    _ -> Ok(More)
  }
}

fn block_failure(
  conn: sqlight.Connection,
  row: sql.BindingRow,
  reason: String,
) -> Result(Next, String) {
  use _ <- result.map(sql.block(conn, reason, row.session, row.grant_token))
  Idle
}

fn backoff(failures: Int) -> Int {
  case failures {
    0 -> 5000
    1 -> 15_000
    2 -> 30_000
    3 -> 60_000
    4 -> 120_000
    _ -> 300_000
  }
}

fn claim(
  access: ledger.Access,
  row: sql.BindingRow,
  message: sql.PendingRow,
  attempted: Int,
) -> Result(Nil, String) {
  use d <- result.try(config.load())
  use conn, enabled <- ledger.with_default(access)
  use <- storage.transaction(conn)
  use current <- result.try(ledger.current_in(
    access,
    enabled,
    conn,
    row.session,
    d,
  ))
  use pending <- result.try(
    sql.pending(conn, row.session) |> albedo_sqlite.optional_first,
  )
  use <- bool.guard(
    current.grant_token != row.grant_token
      || current.remote != row.remote
      || pending != Some(message),
    Error("The Honcho delivery changed"),
  )
  use _ <- result.try(case message.copy_remote, current.clone_requested {
    "", 0 -> Ok(Nil)
    _, _ ->
      forks.check(conn, message, ledger.current_in(access, enabled, conn, _, d))
  })
  sql.attempt(conn, attempted, row.session, message.source_key)
}

fn send_one(
  access: ledger.Access,
  row: sql.BindingRow,
  message: sql.PendingRow,
) -> Result(Nil, client.Failure) {
  let d = ledger.dest(row)
  let check = fn() { claim(access, row, message, message.attempted) }
  let sent = case message.attempted {
    0 -> {
      // The first successful send proves the destination already exists.
      use _ <- result.try(case row.last_delivery {
        0 -> client.ensure(d, row.remote, check)
        _ -> Ok(Nil)
      })
      use #(peer, content, created) <- result.try(case message.copy_remote {
        "" -> Ok(#(message.peer, message.content, message.created))
        remote ->
          client.copy_part(
            d,
            remote,
            message.copy_source,
            message.copy_receipt,
            check,
          )
      })
      case
        client.create(
          d,
          row.remote,
          peer,
          message.source_key,
          content,
          created,
          message.copy_remote != "",
          fn() { claim(access, row, message, 1) },
        )
      {
        Ok(id) -> Ok(id)
        Error(client.Unknown(reason)) -> Error(client.Unknown(reason))
        Error(failure) -> {
          // These outcomes are definite failures, so the next attempt can
          // create the same source part again.
          use _ <- result.try(
            storage.writing(access.storage, sql.attempt(
              _,
              0,
              row.session,
              message.source_key,
            ))
            |> result.map_error(client.Retry),
          )
          Error(failure)
        }
      }
    }
    _ -> {
      use found <- result.try(client.find(
        d,
        row.remote,
        message.source_key,
        check,
      ))
      option.to_result(found, client.Unknown(unconfirmed))
    }
  }
  use receipt <- result.try(sent)
  let saved = {
    use conn <- storage.writing(access.storage)
    use <- storage.transaction(conn)
    use head <- result.try(
      sql.pending(conn, row.session) |> albedo_sqlite.optional_first,
    )
    use <- bool.guard(
      option.map(head, fn(p) { p.source_key }) != Some(message.source_key),
      Ok(False),
    )
    use _ <- result.try(sql.record_receipt(
      conn,
      row.session,
      message.seq,
      message.part,
      message.source_key,
      receipt,
    ))
    use _ <- result.try(sql.remove(conn, row.session, message.source_key))
    use _ <- result.map(sql.record_success(
      conn,
      albedo_clock.system_ms(),
      row.session,
      row.grant_token,
    ))
    True
  }
  use acknowledged <- result.map(result.map_error(saved, client.Retry))
  case acknowledged && row.last_delivery == 0 {
    True -> report(row.session, "first delivery acknowledged")
    False -> Nil
  }
}
