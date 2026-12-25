//// Concurrent bounded delivery workers: one queued queue across sessions, up to
//// `max_running` concurrent session tasks, and at most one in-flight task per
//// `#(Kind, session)` so outbox head ordering never races within a session.

import albedo_clock
import albedo_ext_honcho/client
import albedo_ext_honcho/config
import albedo_ext_honcho/discord
import albedo_ext_honcho/forks
import albedo_ext_honcho/generated/sql/discord_sql
import albedo_ext_honcho/generated/sql/ledger_sql as sql
import albedo_ext_honcho/ledger
import albedo_process
import albedo_process/actor_call
import albedo_sdk/log
import albedo_sdk/network_context
import albedo_sdk/release_queue
import albedo_sdk/selection
import albedo_sdk/storage
import albedo_sqlite
import gleam/bool
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/result
import gleam/set.{type Set}
import sqlight

const max_running = 8

pub opaque type Manager {
  Manager(name: process.Name(Event))
}

pub type Message {
  Start
  Wake(session: String)
  DiscordWake(session: String)
}

type Kind {
  Owner
  Discord
}

type Key =
  #(Kind, String)

type Event {
  External(Message)
  Inventory(Subject(release_queue.Activity))
  RetryTimer(Key, Int)
  Finished(Key, Pid, Result(Next, String))
  WorkerExit(process.ExitMessage)
}

type State {
  State(
    self: Subject(Event),
    done: Subject(#(Key, Pid, Result(Next, String))),
    retry: Subject(#(Key, Int)),
    running: Dict(Key, Pid),
    by_pid: Dict(Pid, Key),
    queued: List(Key),
    dirty: Set(Key),
    timers: Dict(Key, #(Int, process.Timer)),
    next_timer: Int,
    recovering: Bool,
  )
}

pub fn new() -> Manager {
  Manager(process.new_name("albedo_honcho_delivery"))
}

pub fn wake_discord(manager: Manager, session: String) -> Nil {
  send(manager, DiscordWake(session))
}

pub fn send(manager: Manager, message: Message) -> Nil {
  actor_call.try_send(process.named_subject(manager.name), External(message))
}

/// Snapshot the delivery actor without dispatching, waking or changing work.
pub fn activity(manager: Manager) -> Result(release_queue.Activity, String) {
  actor_call.try_call(process.named_subject(manager.name), 1000, Inventory)
  |> result.replace_error("Honcho delivery inventory unavailable")
}

pub fn start(
  manager: Manager,
  access: ledger.Access,
  allowed: discord.Allowed,
  reply: discord.Reply,
) -> Result(actor.Started(Nil), actor.StartError) {
  actor.new_with_initialiser(5000, fn(self) {
    log.warning("honcho: delivery worker started")
    process.trap_exits(True)
    let done: Subject(#(Key, Pid, Result(Next, String))) = process.new_subject()
    let retry: Subject(#(Key, Int)) = process.new_subject()
    let selector =
      process.new_selector()
      |> process.select(self)
      |> process.select_map(done, fn(item: #(Key, Pid, Result(Next, String))) {
        Finished(item.0, item.1, item.2)
      })
      |> process.select_map(retry, fn(item: #(Key, Int)) {
        RetryTimer(item.0, item.1)
      })
      |> process.select_trapped_exits(WorkerExit)
    process.send(self, External(Start))
    let state =
      State(
        self:,
        done:,
        retry:,
        running: dict.new(),
        by_pid: dict.new(),
        queued: [],
        dirty: set.new(),
        timers: dict.new(),
        next_timer: 1,
        recovering: True,
      )
    Ok(
      actor.initialised(state)
      |> actor.selecting(selector)
      |> actor.returning(Nil),
    )
  })
  |> actor.named(manager.name)
  |> actor.on_message(fn(state, event) {
    handle_event(state, event, access, allowed, reply)
  })
  |> actor.start
}

type Next {
  More
  Idle
  Later(ms: Int)
}

const unconfirmed = "Unconfirmed write. Checking Honcho for its receipt."

fn handle_event(
  state: State,
  event: Event,
  access: ledger.Access,
  allowed: discord.Allowed,
  reply: discord.Reply,
) -> actor.Next(State, Event) {
  case event {
    Inventory(reply) -> {
      process.send(reply, inventory(state))
      actor.continue(state)
    }
    External(Start) -> {
      let jobs =
        storage.reading(access.storage, fn(conn) {
          use owner <- result.try(sql.sessions(conn))
          use incoming <- result.map(discord_sql.sessions(conn))
          list.append(
            list.map(owner, fn(s) { #(Owner, s) }),
            list.map(incoming, fn(s) { #(Discord, s) }),
          )
        })
      case jobs {
        Ok(jobs) ->
          list.fold(jobs, State(..state, recovering: False), enqueue)
          |> dispatch(access, allowed, reply)
          |> actor.continue
        Error(_) -> {
          let _timer =
            albedo_clock.send_after(state.self, 5000, External(Start))
          actor.continue(state)
        }
      }
    }
    External(Wake(session)) ->
      enqueue(state, #(Owner, session))
      |> dispatch(access, allowed, reply)
      |> actor.continue
    External(DiscordWake(session)) ->
      enqueue(state, #(Discord, session))
      |> dispatch(access, allowed, reply)
      |> actor.continue
    RetryTimer(key, timer_id) ->
      case dict.get(state.timers, key) {
        Ok(#(current_id, _)) if current_id == timer_id ->
          State(..state, timers: dict.delete(state.timers, key))
          |> enqueue(key)
          |> dispatch(access, allowed, reply)
          |> actor.continue
        _ -> actor.continue(state)
      }
    Finished(key, pid, outcome) ->
      finish_job(state, key, pid, outcome, access, allowed, reply)
    WorkerExit(exit) -> worker_exited(state, exit, access, allowed, reply)
  }
}

fn inventory(state: State) -> release_queue.Activity {
  release_queue.Activity(
    running: dict.size(state.running),
    queued: list.length(state.queued),
    dirty: set.size(state.dirty),
    retry_timers: dict.size(state.timers),
    recovering: state.recovering,
  )
}

fn finish_job(
  state: State,
  key: Key,
  pid: Pid,
  outcome: Result(Next, String),
  access: ledger.Access,
  allowed: discord.Allowed,
  reply: discord.Reply,
) -> actor.Next(State, Event) {
  case dict.get(state.running, key) == Ok(pid) {
    False -> actor.continue(state)
    True -> {
      let was_dirty = set.contains(state.dirty, key)
      let state =
        State(
          ..state,
          running: dict.delete(state.running, key),
          by_pid: dict.delete(state.by_pid, pid),
          dirty: set.delete(state.dirty, key),
        )
      let state = case was_dirty, outcome {
        True, _ | _, Ok(More) -> enqueue(state, key)
        False, Ok(Idle) -> state
        False, Ok(Later(ms)) -> schedule_retry(state, key, int.max(1, ms))
        False, Error(_) -> schedule_retry(state, key, 5000)
      }
      dispatch(state, access, allowed, reply) |> actor.continue
    }
  }
}

fn worker_exited(
  state: State,
  exit: process.ExitMessage,
  access: ledger.Access,
  allowed: discord.Allowed,
  reply: discord.Reply,
) -> actor.Next(State, Event) {
  case dict.get(state.by_pid, exit.pid) {
    Ok(key) -> {
      let was_dirty = set.contains(state.dirty, key)
      let state =
        State(
          ..state,
          running: dict.delete(state.running, key),
          by_pid: dict.delete(state.by_pid, exit.pid),
          dirty: set.delete(state.dirty, key),
        )
      let state = case was_dirty {
        True -> enqueue(state, key)
        False -> schedule_retry(state, key, 5000)
      }
      dispatch(state, access, allowed, reply) |> actor.continue
    }
    Error(Nil) ->
      case exit.reason {
        process.Normal -> actor.continue(state)
        process.Killed | process.Abnormal(_) -> {
          dict.values(state.running)
          |> list.each(albedo_process.unlink_and_kill)
          actor.stop()
        }
      }
  }
}

fn cancel_retry(state: State, key: Key) -> State {
  case dict.get(state.timers, key) {
    Ok(#(_, timer)) -> {
      let _cancelled = process.cancel_timer(timer)
      State(..state, timers: dict.delete(state.timers, key))
    }
    Error(_) -> state
  }
}

fn schedule_retry(state: State, key: Key, delay: Int) -> State {
  let state = cancel_retry(state, key)
  let id = state.next_timer
  let timer = albedo_clock.send_after(state.retry, delay, #(key, id))
  State(
    ..state,
    timers: dict.insert(state.timers, key, #(id, timer)),
    next_timer: id + 1,
  )
}

fn enqueue(state: State, key: Key) -> State {
  let state = cancel_retry(state, key)
  case dict.has_key(state.running, key) {
    True -> State(..state, dirty: set.insert(state.dirty, key))
    False ->
      case list.contains(state.queued, key) {
        True -> state
        False -> State(..state, queued: list.append(state.queued, [key]))
      }
  }
}

fn dispatch(
  state: State,
  access: ledger.Access,
  allowed: discord.Allowed,
  reply: discord.Reply,
) -> State {
  case dict.size(state.running) < max_running, state.queued {
    True, [key, ..rest] -> {
      let done = state.done
      case
        network_context.spawn_tracked("honcho", fn() {
          run_delivery_attempt(access, allowed, reply, key, done)
        })
      {
        Ok(pid) -> {
          let state =
            State(
              ..state,
              running: dict.insert(state.running, key, pid),
              by_pid: dict.insert(state.by_pid, pid, key),
              queued: rest,
            )
          dispatch(state, access, allowed, reply)
        }
        Error(_) -> schedule_retry(State(..state, queued: rest), key, 5000)
      }
    }
    _, _ -> state
  }
}

fn run_delivery_attempt(
  access: ledger.Access,
  allowed: discord.Allowed,
  reply: discord.Reply,
  key: Key,
  done: Subject(#(Key, Pid, Result(Next, String))),
) -> Bool {
  let outcome = run_key(access, allowed, reply, key)
  process.send(done, #(key, process.self(), outcome))
  case outcome {
    Ok(Later(_)) | Error(_) -> False
    Ok(_) -> True
  }
}

fn run_key(
  access: ledger.Access,
  allowed: discord.Allowed,
  reply: discord.Reply,
  key: Key,
) -> Result(Next, String) {
  case key {
    #(Owner, session) -> run_owner(access, session)
    #(Discord, session) ->
      discord.step(allowed, access, session, reply)
      |> result.map(fn(step) {
        case step {
          discord.More -> More
          discord.Later(delay) -> Later(delay)
          discord.Empty -> Idle
        }
      })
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
    deliver_batch(access, row)
  })
  use d <- result.try(config.owner_config())
  use step <- result.try(
    ledger.with_default(access, fn(conn, enabled) {
      use <- storage.transaction(conn)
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
    forks.Ready -> deliver_batch(access, row)
  }
}

fn deliver_batch(
  access: ledger.Access,
  row: sql.BindingRow,
) -> Result(Next, String) {
  let session = row.session
  use <- bool.lazy_guard(
    !selection.deliverable(access.storage, session, "honcho"),
    fn() {
      use _ <- result.map(ledger.inspection(access, session))
      Idle
    },
  )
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
    Some(message) -> deliver_pending(access, row, message)
  }
}

fn deliver_pending(
  access: ledger.Access,
  row: sql.BindingRow,
  message: sql.PendingRow,
) -> Result(Next, String) {
  case send_one(access, row, message) {
    Ok(_) -> Ok(More)
    Error(failure) -> {
      use next <- result.map(settle_failure(access, row, message, failure))
      report_delivery_failure(row, message, next, failure)
      next
    }
  }
}

fn report_delivery_failure(
  row: sql.BindingRow,
  message: sql.PendingRow,
  next: Next,
  failure: client.Failure,
) -> Nil {
  case next, failure {
    Idle, _ -> report(row.session, "delivery paused; see /honcho")
    Later(_), client.Unknown(_)
      if message.attempted == 1 && row.blocked != unconfirmed
    -> report(row.session, "awaiting confirmation from Honcho")
    Later(ms), _ if row.failures == 0 && row.blocked != unconfirmed ->
      report(row.session, "delivery retry in " <> int.to_string(ms) <> " ms")
    _, _ -> Nil
  }
}

fn report(session: String, event: String) -> Nil {
  log.warning("honcho: session " <> session <> ": " <> event)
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
      settle_head_failure(conn, row, message, head, failure)
    _ -> Ok(More)
  }
}

fn settle_head_failure(
  conn: sqlight.Connection,
  row: sql.BindingRow,
  message: sql.PendingRow,
  head: sql.PendingRow,
  failure: client.Failure,
) -> Result(Next, String) {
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
    client.Refused(reason) | client.Absent(reason) ->
      settle_refused(conn, row, head, reason)
  }
}

fn settle_refused(
  conn: sqlight.Connection,
  row: sql.BindingRow,
  head: sql.PendingRow,
  reason: String,
) -> Result(Next, String) {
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
  use d <- result.try(config.owner_config())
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
  let dest = ledger.dest(row)
  let check = fn() { claim(access, row, message, message.attempted) }
  let sent = case message.attempted {
    0 -> {
      // The first successful send proves the destination already exists.
      use _ <- result.try(case row.last_delivery {
        0 -> client.ensure(dest, row.remote, check)
        _ -> Ok(Nil)
      })
      use #(peer, content, created) <- result.try(case message.copy_remote {
        "" -> Ok(#(message.peer, message.content, message.created))
        remote ->
          client.copy_part(
            dest,
            remote,
            message.copy_source,
            message.copy_receipt,
            check,
          )
      })
      case
        client.create(
          dest,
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
        dest,
        row.remote,
        message.source_key,
        check,
      ))
      option.to_result(found, client.Unknown(unconfirmed))
    }
  }
  use receipt <- result.try(sent)
  acknowledge_delivery(access, row, message, receipt)
}

fn acknowledge_delivery(
  access: ledger.Access,
  row: sql.BindingRow,
  message: sql.PendingRow,
  receipt: String,
) -> Result(Nil, client.Failure) {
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
