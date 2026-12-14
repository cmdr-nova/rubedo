//// Daemon-owned Claude Code channel listeners. A session subscribes to a
//// configured server whose saved settings turn `channel` on
//// (`channels_ledger`), and one linked worker per stored (session, server)
//// pair holds that pair's own persistent client and posts each event the
//// server pushes into the session's inbox, so an event wakes an idle session.
////
//// The manager rereads the stored pairs once a tick, and the channel
//// settings while any pair is stored. It starts a worker for a new pair,
//// tells a running one when its server definition or the quiet window
//// changed, and stops the pairs that unsubscribed, whose server no longer
//// offers a channel, or whose session stopped taking MCP events. A worker
//// closes its connection when the manager tells it Stop, and ends with the
//// manager it is linked to, after which the client's owner death closes the
//// connection. A restarted manager therefore never leaves a listener behind.
////
//// Notifications carry no id and are never acknowledged, so nothing dedupes
//// or replays them: one pushed while no listener is connected is lost.

import albedo_clock
import albedo_env/log
import albedo_ext_mcp/channels_config.{type Config, type Server}
import albedo_ext_mcp/channels_ledger.{type Deliverable}
import albedo_ext_mcp/channels_wire
import albedo_ext_mcp/client
import albedo_ext_mcp/endpoint
import albedo_ext_mcp/identity
import albedo_ext_mcp/leases.{type Leases}
import albedo_protect
import albedo_sdk/input
import albedo_sdk/network_context
import albedo_sdk/storage
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/set.{type Set}

/// How often the manager rereads the stored pairs.
const tick_ms = 2000

const startup_timeout_ms = 5000

/// How long a worker waits in the lease queue before leaving its open due.
const claim_timeout_ms = 60_000

/// Most opens allowed at once, across every worker.
const max_network_leases = 8

/// How long a worker waits before its first retry of a server that did not
/// open, and the longest it waits.
const retry_first_ms = 1000

const retry_limit_ms = 60_000

/// How often a listening worker reports that it is. A session that
/// unsubscribes and subscribes again stores a new row, which the worker
/// never hears of.
const report_ms = 30_000

/// Whether a session still takes channel events.
pub type Standing {
  /// The session selects MCP, is not moving, and is not a closed child or
  /// peer.
  Listening
  /// Not listened to now: MCP is turned off for it, or it is moving.
  Suspended
  /// Closed for good, so its subscriptions are removed.
  Ended
}

/// A (session, server) pair; each has at most one worker.
pub type Pair =
  #(String, String)

/// One open connection, as its worker holds it.
pub type Opened {
  Opened(
    /// The client's process, which the worker monitors.
    pid: Pid,
    /// Registers the callback each pushed event reaches.
    listen: fn(fn(channels_wire.Event) -> Nil) -> Nil,
    /// Closes the connection within a bounded wait.
    close: fn() -> Nil,
  )
}

/// Why a server gave its worker no connection to listen on.
pub type Refusal {
  /// It did not open, and is tried again after a backoff.
  Unreachable(reason: String)
  /// It opened but offers no channel, and is not tried again until its
  /// configuration changes.
  Unusable(reason: String)
}

/// The reads and effects a manager uses, so a test can place each one.
/// `seams` builds production's.
pub type Seams {
  Seams(
    /// The channel settings, read once a tick while any pair is stored.
    config: fn() -> Result(Config, String),
    /// The stored subscriptions, read once a tick.
    pairs: fn() -> Result(List(Pair), String),
    standing: fn(String) -> Standing,
    /// Removes the subscriptions of a session that ended.
    end_session: fn(String) -> Nil,
    /// Opens one server's client for the calling worker, which owns it.
    open: fn(String, Server) -> Result(Opened, Refusal),
    /// Posts one rendered event to the pair's session with the quiet window;
    /// Ok(False) when the session no longer takes it.
    post: fn(Pair, String, Int) -> Result(Bool, String),
    /// Records where a pair's listener stands.
    report: fn(Pair, channels_ledger.Status, Option(String)) -> Nil,
  )
}

/// Production's seams over the extension's store and the daemon's inbox.
pub fn seams(
  scope: storage.Storage,
  inbox: input.Inbox,
  deliverable: Deliverable,
  standing: fn(String) -> Standing,
) -> Seams {
  Seams(
    config: channels_config.read,
    pairs: fn() { channels_ledger.pairs(scope) },
    standing:,
    end_session: fn(session) {
      let _removed = channels_ledger.end_session(scope, session)
      Nil
    },
    open: fn(session, server) { open(scope, session, server) },
    post: fn(pair, body, debounce_ms) {
      channels_ledger.post(
        scope,
        inbox,
        deliverable,
        pair.0,
        pair.1,
        body,
        debounce_ms,
      )
    },
    report: fn(pair, status, detail) {
      let _reported =
        channels_ledger.report(scope, pair.0, pair.1, status, detail)
      Nil
    },
  )
}

/// Opens `server`'s client with the calling worker as its owner, when the
/// server offers a channel it can push on.
fn open(
  scope: storage.Storage,
  session: String,
  server: Server,
) -> Result(Opened, Refusal) {
  use opened <- result.try(
    endpoint.open(
      server.name,
      server.definition,
      server.secret,
      endpoint.Owner(process.self()),
      identity.of(scope, session),
    )
    |> result.map_error(fn(refusal) {
      case refusal {
        endpoint.Unavailable(failure) -> Unreachable(failure.reason)
        endpoint.SignIn(reason) ->
          Unreachable("the MCP server requires a sign-in: " <> reason)
      }
    }),
  )
  let http =
    decode.run(server.definition, decode.at(["type"], decode.string))
    == Ok("http")
  let unusable = case client.channel(opened.client) {
    False -> Some("the server declared no claude/channel capability")
    // A 2026-07-28 HTTP server streams only the list changes a client
    // subscribes to, so it has nowhere to push a channel event.
    True if http ->
      case client.modern(opened.client) {
        True -> Some("a 2026-07-28 HTTP server has no stream for its channel")
        False -> None
      }
    True -> None
  }
  case unusable {
    Some(reason) -> {
      endpoint.close(opened)
      Error(Unusable(reason))
    }
    None ->
      Ok(
        Opened(
          pid: endpoint.pid(opened),
          listen: client.on_channel(opened.client, _),
          close: fn() { endpoint.close(opened) },
        ),
      )
  }
}

type Message {
  Tick
  Claim(worker: Pid, reply: Subject(Nil))
  Release(worker: Pid)
}

/// What the manager tells a worker.
type Command {
  /// Keep listening with this server and quiet window.
  Keep(server: Server, debounce_ms: Int)
  Stop
}

/// What a worker was last told, so an unchanged pair is left alone.
type Sent {
  Sent(fingerprint: String, debounce_ms: Int)
}

type Worker {
  Worker(pid: Pid, tell: Subject(Command), sent: Sent)
}

type State {
  State(
    seams: Seams,
    self: Subject(Message),
    workers: Dict(Pair, Worker),
    /// The opens its workers run under.
    leases: Leases,
    /// The servers that turn their channel on but cannot be opened as saved,
    /// as last logged, so each change is logged once.
    refused: List(#(String, String)),
    /// The stored pairs whose server offers no channel, as last reported.
    unoffered: Set(Pair),
    /// Spawns a worker linked to the manager.
    spawn: fn(fn() -> Nil) -> Pid,
  )
}

/// What a worker's loop keeps.
type Context {
  Context(
    seams: Seams,
    manager: Subject(Message),
    pair: Pair,
    /// What the manager says next.
    wake: Subject(Command),
    /// Each event the connection pushes. The client's callback only sends
    /// here, so the client's own loop never waits on a storage write.
    pushed: Subject(channels_wire.Event),
  )
}

/// A worker's connection: the client process it monitors, and how to close
/// it.
type Connected {
  Connected(fingerprint: String, monitor: process.Monitor, close: fn() -> Nil)
}

/// Where a worker is.
type Held {
  /// No connection, and the next attempt is due at `retry_at`.
  Waiting(failures: Int, retry_at: Int)
  /// The server offers no channel as it is configured, so it is not asked
  /// again until its fingerprint changes.
  Unarmed(fingerprint: String)
  /// The connection is open, with the callback registered.
  Armed(Connected)
}

/// What a wait ended with.
type Wait {
  Told(Command)
  Pushed(channels_wire.Event)
  /// The connection's client process ended.
  Lost
  /// The wait ran out.
  Idle
}

pub fn start(seams: Seams) -> Result(actor.Started(Nil), actor.StartError) {
  start_spawning(seams, network_context.spawn)
}

/// `start`, with each worker spawned by `spawn`, so a test can hold one back.
pub fn start_spawning(
  seams: Seams,
  spawn: fn(fn() -> Nil) -> Pid,
) -> Result(actor.Started(Nil), actor.StartError) {
  actor.new_with_initialiser(startup_timeout_ms, fn(self) {
    process.send(self, Tick)
    Ok(
      actor.initialised(State(
        seams,
        self,
        dict.new(),
        leases.new(max_network_leases),
        [],
        set.new(),
        spawn,
      ))
      |> actor.returning(Nil),
    )
  })
  |> actor.on_message(handle)
  |> actor.start
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Claim(worker, reply) ->
      actor.continue(
        State(..state, leases: leases.claim(state.leases, worker, reply)),
      )
    Release(worker) ->
      actor.continue(
        State(..state, leases: leases.release(state.leases, worker)),
      )
    Tick -> {
      let workers =
        dict.filter(state.workers, fn(_, worker) {
          process.is_alive(worker.pid)
        })
      let state = reconcile(State(..state, workers:))
      let _timer = albedo_clock.send_after(state.self, tick_ms, Tick)
      actor.continue(State(..state, leases: leases.sweep(state.leases)))
    }
  }
}

/// Start and stop workers for the pairs the subscriptions and settings ask
/// for. A failed read changes nothing: live listeners stay up rather than
/// being stopped on a guess.
fn reconcile(state: State) -> State {
  case state.seams.pairs(), dict.is_empty(state.workers) {
    Error(_), _ -> state
    // Nothing is subscribed and nothing listens, so the settings are not
    // read at all.
    Ok([]), True -> state
    Ok(pairs), _ ->
      case state.seams.config() {
        Error(_) -> state
        Ok(config) -> {
          let refused = logged(state.refused, config.refused)
          let #(wanted, unoffered) = wanted(state.seams, config, pairs)
          set.difference(unoffered, state.unoffered)
          |> set.each(state.seams.report(
            _,
            channels_ledger.Unavailable,
            Some("the server is not configured as a channel"),
          ))
          let workers = apply(state, wanted)
          State(..state, workers:, refused:, unoffered:)
        }
      }
  }
}

/// Log the servers that turn their channel on but cannot be opened as saved,
/// once per change rather than once per tick.
fn logged(
  before: List(#(String, String)),
  refused: List(#(String, String)),
) -> List(#(String, String)) {
  case before == refused {
    True -> Nil
    False ->
      list.each(refused, fn(note) {
        log.warning("MCP channel server " <> note.0 <> ": " <> note.1)
      })
  }
  refused
}

/// The pairs to listen on, with what each worker needs, and the pairs whose
/// server offers no channel. A session that ended has its subscriptions
/// removed; a suspended one is asked again next tick.
fn wanted(
  seams: Seams,
  config: Config,
  pairs: List(Pair),
) -> #(Dict(Pair, #(Server, Int)), Set(Pair)) {
  let servers =
    dict.from_list(
      list.map(config.servers, fn(server) { #(server.name, server) }),
    )
  let standings =
    list.map(pairs, fn(pair) { pair.0 })
    |> list.unique
    |> list.map(fn(session) { #(session, seams.standing(session)) })
    |> dict.from_list
  dict.each(standings, fn(session, standing) {
    case standing {
      Ended -> seams.end_session(session)
      Listening | Suspended -> Nil
    }
  })
  list.fold(pairs, #(dict.new(), set.new()), fn(found, pair) {
    case dict.get(standings, pair.0), dict.get(servers, pair.1) {
      Ok(Listening), Ok(server) -> #(
        dict.insert(found.0, pair, #(server, config.debounce_ms)),
        found.1,
      )
      Ok(Listening), Error(Nil) -> #(found.0, set.insert(found.1, pair))
      _, _ -> found
    }
  })
}

fn apply(
  state: State,
  wanted: Dict(Pair, #(Server, Int)),
) -> Dict(Pair, Worker) {
  let kept =
    dict.fold(state.workers, dict.new(), fn(kept, pair, worker) {
      case dict.get(wanted, pair) {
        Error(Nil) -> {
          process.send(worker.tell, Stop)
          kept
        }
        Ok(#(server, debounce_ms)) -> {
          let sent = Sent(server.fingerprint, debounce_ms)
          case sent == worker.sent {
            True -> Nil
            False -> process.send(worker.tell, Keep(server, debounce_ms))
          }
          dict.insert(kept, pair, Worker(..worker, sent:))
        }
      }
    })
  dict.fold(wanted, kept, fn(workers, pair, want) {
    case dict.has_key(workers, pair) {
      True -> workers
      False ->
        case spawn_worker(state, pair, want) {
          Ok(worker) -> dict.insert(workers, pair, worker)
          Error(Nil) -> workers
        }
    }
  })
}

fn spawn_worker(
  state: State,
  pair: Pair,
  want: #(Server, Int),
) -> Result(Worker, Nil) {
  let #(server, debounce_ms) = want
  let State(seams:, self: manager, spawn:, ..) = state
  let started = process.new_subject()
  // Linked: a manager that is killed takes its workers with it.
  let pid =
    spawn(fn() {
      let wake = process.new_subject()
      process.send(started, wake)
      let context = Context(seams, manager, pair, wake, process.new_subject())
      let _completed =
        albedo_protect.attempt(fn() {
          step(context, server, debounce_ms, Waiting(0, now()))
        })
      Nil
    })
  case process.receive(started, startup_timeout_ms) {
    Ok(wake) -> Ok(Worker(pid, wake, Sent(server.fingerprint, debounce_ms)))
    // Without the kill it would listen beside the worker that replaces it.
    Error(Nil) -> {
      // Unlinked first, so the kill does not end the manager too.
      process.unlink(pid)
      process.kill(pid)
      Error(Nil)
    }
  }
}

/// Keep this pair's listener until the manager stops it: open the server,
/// register the callback, and wait for what the manager or the connection
/// says next.
fn step(context: Context, server: Server, debounce_ms: Int, held: Held) -> Nil {
  case held {
    Waiting(failures, retry_at) ->
      step_waiting(context, server, debounce_ms, held, failures, retry_at)
    Unarmed(fingerprint) ->
      step_unarmed(context, server, debounce_ms, held, fingerprint)
    Armed(connection) ->
      step_armed(context, server, debounce_ms, held, connection)
  }
}

fn step_waiting(
  context: Context,
  server: Server,
  debounce_ms: Int,
  held: Held,
  failures: Int,
  retry_at: Int,
) -> Nil {
  case await(context, None, Some(int.max(0, retry_at - now()))) {
    Told(Stop) -> Nil
    Told(Keep(next, ms)) -> step(context, next, ms, open_held(context, next, 0))
    // An event a connection that ended had queued: nothing replays it.
    Pushed(_) -> step(context, server, debounce_ms, held)
    Lost | Idle ->
      step(context, server, debounce_ms, open_held(context, server, failures))
  }
}

fn step_unarmed(
  context: Context,
  server: Server,
  debounce_ms: Int,
  held: Held,
  fingerprint: String,
) -> Nil {
  case await(context, None, None) {
    Told(Stop) -> Nil
    Told(Keep(next, ms)) if next.fingerprint == fingerprint ->
      step(context, next, ms, held)
    Told(Keep(next, ms)) -> step(context, next, ms, open_held(context, next, 0))
    Pushed(_) | Lost | Idle -> step(context, server, debounce_ms, held)
  }
}

fn step_armed(
  context: Context,
  server: Server,
  debounce_ms: Int,
  held: Held,
  connection: Connected,
) -> Nil {
  case
    await(context, Some(connection), Some(albedo_clock.delay_ms(report_ms)))
  {
    Told(Stop) -> connection.close()
    // A changed quiet window needs no new connection; a changed
    // definition does.
    Told(Keep(next, ms)) if next.fingerprint == connection.fingerprint ->
      step(context, next, ms, held)
    Told(Keep(next, ms)) -> {
      connection.close()
      step(context, next, ms, open_held(context, next, 0))
    }
    Pushed(event) -> {
      deliver(context, server.name, debounce_ms, event)
      step(context, server, debounce_ms, held)
    }
    // Opened again after one backoff step, so a server that keeps
    // dropping its connection cannot spin the worker.
    Lost -> {
      let reason = "the connection to the server ended"
      context.seams.report(
        context.pair,
        channels_ledger.Connecting,
        Some(reason),
      )
      step(context, server, debounce_ms, retrying(1))
    }
    Idle -> {
      context.seams.report(context.pair, channels_ledger.Listening, None)
      step(context, server, debounce_ms, held)
    }
  }
}

/// Open `server`'s client under a lease and register the callback, and
/// report where the listener stands now.
fn open_held(context: Context, server: Server, failures: Int) -> Held {
  let report = fn(status, detail) {
    context.seams.report(context.pair, status, detail)
  }
  let opened =
    leases.hold(context.manager, Claim, Release, claim_timeout_ms, fn() {
      context.seams.open(context.pair.0, server)
    })
  case opened {
    // No lease came in time, so nothing was opened.
    Error(Nil) -> retrying(failures + 1)
    Ok(Error(Unreachable(reason))) -> {
      report(channels_ledger.Connecting, Some(reason))
      retrying(failures + 1)
    }
    Ok(Error(Unusable(reason))) -> {
      report(channels_ledger.Unavailable, Some(reason))
      Unarmed(server.fingerprint)
    }
    Ok(Ok(opened)) -> {
      opened.listen(process.send(context.pushed, _))
      report(channels_ledger.Listening, None)
      Armed(Connected(
        server.fingerprint,
        process.monitor(opened.pid),
        opened.close,
      ))
    }
  }
}

/// Post one pushed event into the pair's session. One the session no longer
/// takes is dropped; one its inbox has no room for is dropped and logged.
fn deliver(
  context: Context,
  server: String,
  debounce_ms: Int,
  event: channels_wire.Event,
) -> Nil {
  let body = channels_wire.render(server, event)
  case context.seams.post(context.pair, body, debounce_ms) {
    Ok(_) -> Nil
    Error(reason) ->
      log.warning(
        "MCP channel event from " <> server <> " was not posted: " <> reason,
      )
  }
}

/// Wait for the manager's next word, a pushed event, or the connection's
/// end, for at most `timeout` milliseconds when one is given.
fn await(
  context: Context,
  connection: Option(Connected),
  timeout: Option(Int),
) -> Wait {
  let selector =
    process.new_selector()
    |> process.select_map(context.wake, Told)
    |> process.select_map(context.pushed, Pushed)
  let selector = case connection {
    Some(connection) ->
      process.select_specific_monitor(selector, connection.monitor, fn(_) {
        Lost
      })
    None -> selector
  }
  case timeout {
    Some(ms) -> process.selector_receive(selector, ms) |> result.unwrap(Idle)
    None -> process.selector_receive_forever(selector)
  }
}

/// The monotonic clock can be negative, so "now" is read, never written as
/// zero.
fn now() -> Int {
  albedo_clock.monotonic_ms()
}

/// Waiting for the next open: one second after the first failure, then
/// doubling, up to a minute.
fn retrying(failures: Int) -> Held {
  let doublings = int.clamp(failures - 1, 0, 6)
  let delay =
    int.min(
      retry_first_ms * int.bitwise_shift_left(1, doublings),
      retry_limit_ms,
    )
  Waiting(failures, now() + albedo_clock.delay_ms(delay))
}
