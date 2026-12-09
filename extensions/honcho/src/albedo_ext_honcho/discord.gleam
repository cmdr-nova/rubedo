//// Durable memory for authorized Discord messages. Each visible audience is
//// limited to one bot, channel and author. A recall answer uses the original
//// message's destination, outside Albedo's shared model transcript.

import albedo_bytes/digest
import albedo_bytes/scalars
import albedo_clock
import albedo_ext_honcho/client
import albedo_ext_honcho/config
import albedo_ext_honcho/generated/sql/discord_sql as sql
import albedo_ext_honcho/ledger
import albedo_sdk/peers
import albedo_sdk/selection
import albedo_sdk/session_info
import albedo_sdk/sessions
import albedo_sdk/storage
import albedo_sqlite
import gleam/bool
import gleam/int
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

pub type Event {
  Event(
    session: String,
    bot: String,
    author: String,
    channel: String,
    message: String,
    content: String,
    question: Option(String),
    created_at: Option(String),
  )
}

pub type Allowed =
  fn(String, String, String, String, String) -> Result(Bool, String)

pub type Reply =
  fn(String, String, String, String, String) -> Result(Nil, peers.ReplyFailure)

fn key(parts: List(String)) -> String {
  let encoded = json.array(parts, json.string) |> json.to_string
  digest.hex(digest.sha256(<<encoded:utf8>>))
}

fn target(dest: config.Destination) -> String {
  key([dest.endpoint, dest.workspace])
}

/// In the caller's ingress transaction, capture only events authorized at
/// arrival. If memory is unavailable, ordinary Discord intake still proceeds.
/// The caller reads `destination` (`config.discord`) before taking the
/// writer, because it comes from settings read under the settings lock. The
/// global default is read here, in the transaction, from SQLite.
pub fn capture(
  db: storage.Storage,
  conn: sqlight.Connection,
  destination: Result(config.Destination, String),
  attachment: ledger.Lookup,
  event: Event,
) -> Result(Bool, String) {
  case destination {
    Error(_) -> Ok(False)
    Ok(dest) -> {
      use #(bot, epoch) <- result.try(attachment(event.session))
      use <- bool.guard(bot != Some(event.bot) || epoch == "", Ok(False))
      let enabled_by_default = selection.default_in(db, conn, "honcho")
      use <- bool.guard(
        !selection.deliverable_in(db, conn, event.session, "honcho"),
        Ok(False),
      )
      use grant <- result.try(selection.acquire_effective_grant_in(
        db,
        conn,
        event.session,
        enabled_by_default,
      ))
      case grant {
        None -> Ok(False)
        Some(token) ->
          sql.enqueue(
            conn,
            event.session,
            event.bot,
            epoch,
            event.channel,
            event.author,
            event.message,
            token,
            target(dest),
            option.unwrap(event.question, event.content),
            case event.question {
              Some(_) -> 1
              None -> 0
            },
            event.created_at,
            albedo_clock.system_ms(),
          )
          |> result.replace(True)
      }
    }
  }
}

pub type Step {
  Empty
  More
  Later(Int)
}

fn authorized(
  allowed: Allowed,
  access: ledger.Access,
  conn: sqlight.Connection,
  enabled: Bool,
  job: sql.PendingRow,
  dest_result: Result(config.Destination, String),
) -> Result(Bool, String) {
  use standing <- result.try(sessions.standing_in(
    access.storage,
    conn,
    job.session,
  ))
  use <- bool.guard(
    standing != Some(session_info.Standing(False, False)),
    Ok(False),
  )
  use grant <- result.try(selection.effective_grant_in(
    access.storage,
    conn,
    job.session,
    enabled,
  ))
  let deliverable =
    selection.deliverable_in(access.storage, conn, job.session, "honcho")
  use <- bool.lazy_guard(!deliverable || grant == None, fn() {
    use _ <- result.map(ledger.retire_session(conn, job.session))
    False
  })
  case dest_result {
    Error(reason) -> Error(reason)
    Ok(dest) -> {
      use #(bot, epoch) <- result.try(access.attachment(job.session))
      use scope_allowed <- result.map(allowed(
        job.session,
        job.bot,
        job.channel,
        job.author,
        job.message,
      ))
      scope_allowed
      && epoch == job.epoch
      && bot == Some(job.bot)
      && grant == Some(job.grant_token)
      && target(dest) == job.target
    }
  }
}

/// Only the worker owns a pending job. Recheck grant, bot, and destination
/// in the HTTP client's pre-write callback, including for read queries.
fn claim(
  allowed: Allowed,
  access: ledger.Access,
  job: sql.PendingRow,
  mark: fn(sqlight.Connection) -> Result(Nil, String),
) -> Result(Nil, String) {
  use dest <- result.try(config.discord())
  use conn, enabled <- ledger.with_default(access)
  use <- storage.transaction(conn)
  use permitted <- result.try(authorized(
    allowed,
    access,
    conn,
    enabled,
    job,
    Ok(dest),
  ))
  use <- bool.guard(!permitted, Error("Discord memory authorization changed"))
  mark(conn)
}

fn deliver(
  allowed: Allowed,
  access: ledger.Access,
  job: sql.PendingRow,
  base: config.Destination,
  reply: Reply,
) -> Result(Nil, client.Failure) {
  let audience = key([job.bot, job.epoch, job.channel, job.author])
  let dest =
    config.Destination(
      ..base,
      audience: config.Discord,
      human: "discord-human-" <> audience,
      assistant: "discord-assistant-" <> audience,
    )
  let remote = "discord-session-" <> key([audience, job.grant_token])
  let source = "discord-message-" <> key([audience, job.message])
  let check = fn() { claim(allowed, access, job, fn(_) { Ok(Nil) }) }
  let finish = fn() {
    storage.writing(access.storage, sql.finish(_, job.id))
    |> result.map_error(client.Retry)
  }
  case job.recall, job.attempted {
    1, 0 -> {
      use _ <- result.try(client.ensure(dest, remote, check))
      use answer <- result.try(client.chat(dest, remote, job.content, check))
      send_recall(allowed, access, job, answer, reply)
    }
    // `step` drops a recall whose dispatch began before a restart.
    1, _ -> finish()
    _, 0 -> {
      use _ <- result.try(client.ensure(dest, remote, check))
      case
        client.create(
          dest,
          remote,
          dest.human,
          source,
          job.content,
          job.created,
          False,
          fn() { claim(allowed, access, job, sql.attempt(_, 1, job.id)) },
        )
      {
        Ok(_) -> finish()
        Error(client.Unknown(reason)) -> Error(client.Unknown(reason))
        Error(failure) -> {
          use _ <- result.try(
            storage.writing(access.storage, sql.attempt(_, 0, job.id))
            |> result.map_error(client.Retry),
          )
          Error(failure)
        }
      }
    }
    _, _ -> {
      use found <- result.try(client.find(dest, remote, source, check))
      use _ <- result.try(option.to_result(
        found,
        client.Unknown("Awaiting a Discord message receipt"),
      ))
      finish()
    }
  }
}

/// Reply to recall `job` with `answer` at most once. Discord's send has no
/// idempotency token, so the transaction that rechecks the job's authorization
/// also marks it dispatched, and a job still marked on a later step is dropped.
/// A reply refused before anything reached Discord clears the mark, so the job
/// is asked and sent again once the bot is online.
pub fn send_recall(
  allowed: Allowed,
  access: ledger.Access,
  job: sql.PendingRow,
  answer: String,
  reply: Reply,
) -> Result(Nil, client.Failure) {
  let finish = fn() {
    storage.writing(access.storage, sql.finish(_, job.id))
    |> result.map_error(client.Retry)
  }
  use _ <- result.try(
    claim(allowed, access, job, sql.attempt(_, 1, job.id))
    |> result.map_error(client.Retry),
  )
  let sent = case scalars.take(answer, 1000) |> string.trim {
    "" -> Ok(Nil)
    bounded -> reply(job.session, job.bot, job.channel, job.message, bounded)
  }
  case sent {
    Ok(Nil) -> finish()
    Error(peers.NotSent(reason)) -> {
      use _ <- result.try(
        storage.writing(access.storage, sql.attempt(_, 0, job.id))
        |> result.map_error(client.Retry),
      )
      Error(client.Retry(reason))
    }
    Error(peers.MaybeSent(reason)) -> {
      use _ <- result.try(finish())
      Error(client.Refused(reason))
    }
  }
}

pub fn step(
  allowed: Allowed,
  access: ledger.Access,
  session: String,
  reply: Reply,
) -> Result(Step, String) {
  use head <- result.try(
    storage.reading(access.storage, sql.pending(_, session))
    |> albedo_sqlite.optional_first,
  )
  case head {
    None -> Ok(Empty)
    // A recall dispatch began before a restart and its outcome is unknown, so
    // it is dropped before any deadline, configuration, or authorization check
    // can keep it queued.
    Some(job) if job.recall == 1 && job.attempted != 0 -> {
      use _ <- result.map(
        storage.writing(access.storage, sql.finish(_, job.id)),
      )
      More
    }
    Some(job) -> step_job(allowed, access, reply, job)
  }
}

fn step_job(
  allowed: Allowed,
  access: ledger.Access,
  reply: Reply,
  job: sql.PendingRow,
) -> Result(Step, String) {
  let delay = job.next_attempt - albedo_clock.system_ms()
  use <- bool.guard(delay > 0, Ok(Later(delay)))
  let loaded = config.discord()
  let attempt = {
    use permitted <- result.try(
      ledger.with_default(access, fn(conn, enabled) {
        use <- storage.transaction(conn)
        authorized(allowed, access, conn, enabled, job, loaded)
      })
      |> result.map_error(client.Retry),
    )
    case permitted, loaded {
      True, Ok(dest) -> deliver(allowed, access, job, dest, reply)
      False, _ ->
        storage.writing(access.storage, sql.finish(_, job.id))
        |> result.map_error(client.Retry)
      True, Error(reason) -> Error(client.Retry(reason))
    }
  }
  case attempt {
    Ok(_) -> Ok(More)
    Error(_) -> {
      let delay = int.min(300, 5 * { 1 + int.min(job.failures, 59) }) * 1000
      use _ <- result.map(
        storage.writing(access.storage, sql.retry(
          _,
          albedo_clock.system_ms() + delay,
          job.id,
        )),
      )
      More
    }
  }
}
