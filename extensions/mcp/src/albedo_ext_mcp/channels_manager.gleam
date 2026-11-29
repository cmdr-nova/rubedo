//// Daemon-owned Claude Code channel listeners. A configured server whose
//// saved settings turn `channel` on declares
//// `capabilities.experimental["claude/channel"]` and pushes
//// `notifications/claude/channel`; one linked worker per (session, server)
//// holds that pair's own persistent client and posts each pushed event into
//// the session's inbox as external conversation.
////
//// The manager rereads the channel configuration and the sessions that select
//// MCP once a tick. It starts a worker for a new pair, tells a running one when
//// its server definition or its quiet window changed, and stops the pairs the
//// settings, a session's selection, or a session's end no longer ask for. A
//// worker reads no storage about its server, so an unchanged pair costs the
//// manager its listing and nothing else. A worker closes its connection when
//// the manager tells it Stop, when its client process ends, or when it sees the
//// manager's process end: a manager shut down normally tells each worker Stop
//// before it goes, and a killed one takes its workers with it by the exit
//// signal of its link, after which each client's owner death closes that
//// connection. A restarted manager therefore never leaves a listener behind.
////
//// Events take the shared debounce path Discord's ingest takes: each one is
//// filed under its pair's group with a key of its own, and the posting
//// transaction defers that group's held events by `channelDebounceMs`.
//// Notifications carry no id and are never acknowledged, so nothing dedupes
//// them: every one posted once is delivered once.

import albedo_bytes/ids
import albedo_clock
import albedo_env/log
import albedo_ext_mcp/channels_wire
import albedo_ext_mcp/client
import albedo_ext_mcp/endpoint
import albedo_ext_mcp/secrets
import albedo_ext_mcp/servers
import albedo_process/actor_call
import albedo_protect
import albedo_sdk/input
import albedo_sdk/letter
import albedo_sdk/settings
import albedo_sdk/settings_documents
import albedo_sdk/storage
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/set.{type Set}
import gleam/string

/// The quiet window an event waits when the settings name none.
pub const default_debounce_ms = 1500

/// The longest quiet window the settings accept.
pub const max_debounce_ms = 7000

/// How often the manager rereads the channel configuration and the sessions
/// that select MCP.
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

/// One configured server whose saved settings ask for its channel.
pub type Server {
  Server(
    name: String,
    definition: Dynamic,
    secret: Dynamic,
    fingerprint: String,
  )
}

/// The channel configuration: the servers that ask for a listener, in name
/// order, the quiet window each event waits, and the servers that ask for one
/// but cannot use it, with why.
pub type Config {
  Config(
    servers: List(Server),
    debounce_ms: Int,
    refused: List(#(String, String)),
  )
}

/// Whether a session still takes channel events.
pub type Standing {
  /// The session selects MCP, is not moving, and is not a closed child or
  /// peer.
  Listening
  /// Not listened to now: MCP is turned off for it, or it is moving.
  Suspended
  /// Closed for good.
  Ended
}

/// One event to post: the session it is for, the group its pair is filed
/// under, the input itself, and the quiet window its group waits.
pub type Post {
  Post(session: String, group: String, input: input.Input, debounce_ms: Int)
}

/// One open connection, as its worker holds it and as a test's opener builds
/// one.
pub type Opened {
  Opened(
    /// Whether the server declared the channel capability when it opened.
    channel: Bool,
    /// The client's process, which the worker monitors.
    pid: Pid,
    /// Registers the callback each pushed notification reaches; registering
    /// again replaces it.
    listen: fn(fn(Dynamic) -> Nil) -> Nil,
    /// Closes the connection within a bounded wait.
    close: fn() -> Nil,
  )
}

/// The reads and effects a manager uses, so a test can place each one.
pub type Seams {
  Seams(
    /// The servers that ask for a channel now, read once a tick.
    config: fn() -> Result(Config, String),
    /// The sessions that take channel events now, read once a tick. A session
    /// left out is not listened to: it stopped selecting MCP, it is moving, or
    /// it ended.
    sessions: fn() -> Result(List(String), String),
    /// Whether a session still takes events, asked before each post.
    standing: fn(String) -> Standing,
    /// Opens one server's client for the calling worker, which owns it.
    open: fn(Server) -> Result(Opened, String),
    /// Posts one input in a transaction that also defers its group's held
    /// events.
    post: fn(Post) -> Result(Bool, String),
  )
}

/// One event's inbox key, from the node's unique counter: two events never
/// share a key, and the notification itself carries no ID to use.
fn event_key() -> String {
  "mcp-channel:" <> int.to_string(ids.unique_int())
}

/// The quiet window the saved `channelDebounceMs` names, declared so that
/// `/config` shows it and the settings section refuses a value out of range.
pub fn debounce() -> settings.Setting(Int) {
  settings.whole(
    "channelDebounceMs",
    "Channel quiet window",
    "Milliseconds an MCP channel event waits for a quiet window before it joins a turn; 0 posts each event as it arrives.",
    default_debounce_ms,
    0,
    max_debounce_ms,
  )
}

/// A saved `channelDebounceMs`: a whole number of milliseconds from 0 to
/// 7000, else the default. The settings section refuses another value when it
/// is saved; this holds the same bound for a file written by hand.
pub fn debounce_ms(value: Dynamic) -> Int {
  case decode.run(value, decode.int) {
    Ok(ms) if ms >= 0 && ms <= max_debounce_ms -> ms
    _ -> default_debounce_ms
  }
}

/// The servers that ask to be listened to, the quiet window, and the servers
/// that ask but cannot be used, from the `mcp` section as it is saved. One
/// server's unusable settings never stop the others.
pub fn read_config() -> Result(Config, String) {
  use document <- result.try(settings_documents.read(
    settings.home(),
    "extensions.json",
  ))
  use section <- result.try(settings_documents.object(document, "mcp"))
  use definitions <- result.try(definitions(section))
  let debounce_ms =
    dict.get(section, "channelDebounceMs")
    |> result.unwrap(dynamic.nil())
    |> debounce_ms
  let #(servers, refused) =
    definitions
    |> dict.to_list
    |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
    |> list.fold(#([], []), fn(state, entry) {
      case channel_server(entry.0, entry.1) {
        Ok(server) -> #([server, ..state.0], state.1)
        Error(Some(note)) -> #(state.0, [note, ..state.1])
        Error(None) -> state
      }
    })
  Ok(Config(list.reverse(servers), debounce_ms, list.reverse(refused)))
}

fn definitions(
  section: Dict(String, Dynamic),
) -> Result(Dict(String, Dynamic), String) {
  case dict.get(section, "servers") {
    Error(Nil) -> Ok(dict.new())
    Ok(value) ->
      decode.run(value, decode.dict(decode.string, decode.dynamic))
      |> result.replace_error("invalid MCP server definitions")
  }
}

/// One server's saved definition, when it asks for its channel and can be
/// opened as it stands. `Error(Some(note))` names one that asks for a
/// listener it cannot have, for the manager to report once: a `channel` that
/// is not a boolean asks for one it cannot have either, rather than quietly
/// having none.
fn channel_server(
  name: String,
  definition: Dynamic,
) -> Result(Server, Option(#(String, String))) {
  case flag(definition, "enabled", True) {
    False -> Error(None)
    True ->
      case channel_flag(definition) {
        Ok(False) -> Error(None)
        Ok(True) -> openable(name, definition)
        Error(Nil) ->
          Error(Some(#(name, "its channel setting is not a boolean")))
      }
  }
}

/// Whether the server's saved `channel` setting asks for a listener: false
/// when the setting is absent, and an error when it is present but not a
/// boolean.
fn channel_flag(definition: Dynamic) -> Result(Bool, Nil) {
  decode.run(
    definition,
    decode.optional_field("channel", False, decode.bool, decode.success),
  )
  |> result.replace_error(Nil)
}

fn openable(
  name: String,
  definition: Dynamic,
) -> Result(Server, Option(#(String, String))) {
  case secrets.server(name) {
    Error(reason) -> Error(Some(#(name, reason)))
    Ok(secret) ->
      case servers.validate_settings(name, Some(definition), secret) {
        Error(reason) ->
          Error(Some(#(name, "not configured validly: " <> reason)))
        Ok(_) ->
          case servers.fingerprint(definition, secret) {
            Ok(fingerprint) -> Ok(Server(name, definition, secret, fingerprint))
            Error(reason) -> Error(Some(#(name, reason)))
          }
      }
  }
}

fn flag(definition: Dynamic, key: String, default: Bool) -> Bool {
  decode.run(
    definition,
    decode.optional_field(key, default, decode.bool, decode.success),
  )
  |> result.unwrap(default)
}

/// Opens `server`'s client with the calling worker as its owner. Production
/// passes this; a test passes its own opener.
pub fn opener(server: Server) -> Result(Opened, String) {
  use endpoint <- result.try(
    endpoint.open(
      server.name,
      server.definition,
      server.secret,
      endpoint.Owner(process.self()),
    )
    |> result.map_error(fn(refusal) {
      case refusal {
        endpoint.Unreachable -> "the MCP server is unavailable"
        endpoint.SignIn(reason) ->
          "the MCP server requires a sign-in: " <> reason
      }
    }),
  )
  Ok(
    Opened(
      channel: client.channel(endpoint.client),
      pid: endpoint.pid(endpoint),
      listen: fn(notify) { client.on_channel(endpoint.client, notify) },
      close: fn() { endpoint.close(endpoint) },
    ),
  )
}

/// Posts `post`'s input and defers its group's held events in the same
/// transaction, so a session never reads an event before its quiet window is
/// set. The session's standing is read in that transaction too: one that
/// stopped taking events before the commit stores nothing, which is the
/// decisive check, and `deliver`'s earlier look at it only saves the write. A
/// full inbox answers with the reason and posts nothing.
pub fn poster(
  scope: storage.Storage,
  inbox: input.Inbox,
  standing: fn(String) -> Standing,
) -> fn(Post) -> Result(Bool, String) {
  fn(post: Post) {
    storage.writing(scope, fn(connection) {
      storage.transaction(connection, fn() {
        let posted = case standing(post.session) {
          Suspended | Ended -> Ok(False)
          Listening ->
            inbox.post_in(connection, post.input)
            |> result.map_error(input.refused_text)
        }
        use posted <- result.try(posted)
        case posted, post.debounce_ms {
          False, _ -> Ok(False)
          True, 0 -> Ok(True)
          True, ms ->
            inbox.defer_events_in(
              connection,
              post.session,
              post.group,
              input.Debounce(ms),
            )
            |> result.map(fn(_) { True })
        }
      })
    })
  }
}

type Message {
  Tick
  Claim(worker: Pid, reply: Subject(Nil))
  Release(worker: Pid)
}

/// What the manager tells a worker.
type Command {
  /// Keep listening with this server and quiet window; a changed
  /// configuration is read from its fingerprint.
  Keep(server: Server, debounce_ms: Int)
  Stop
}

/// A (session, server) pair; each has at most one worker.
type Pair =
  #(String, String)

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
    /// The servers that ask for a channel they cannot have, as last
    /// reported, so each change is reported once.
    refused: List(#(String, String)),
    workers: Dict(Pair, Worker),
    /// Workers holding an open lease.
    busy: Set(Pid),
    /// Workers waiting for a lease, oldest first.
    waiting: List(#(Pid, Subject(Nil))),
  )
}

/// What a worker's loop keeps.
type Context {
  Context(
    seams: Seams,
    manager: Subject(Message),
    /// The manager's process, whose end stops the worker.
    keeper: process.Monitor,
    pair: Pair,
    /// What the manager says next.
    wake: Subject(Command),
    /// Each notification the connection pushes, as its raw params: the
    /// client's callback only sends, so the client's own loop never waits on
    /// a storage write here.
    pushed: Subject(Dynamic),
  )
}

/// A worker's connection: its client, the process it monitors, and what it
/// registered.
type Connected {
  Connected(
    fingerprint: String,
    monitor: process.Monitor,
    listen: fn(fn(Dynamic) -> Nil) -> Nil,
    close: fn() -> Nil,
  )
}

/// Where a worker is.
type Held {
  /// No connection, and the next attempt is due at `retry_at`.
  Waiting(failures: Int, retry_at: Int)
  /// The server opened without declaring the channel capability, so it is
  /// not asked again until its configuration changes.
  Unarmed(fingerprint: String)
  /// The connection is open, with the callback registered.
  Armed(Connected)
}

/// What a wait ended with.
type Wait {
  /// The manager said what to do next.
  Told(Command)
  /// The connection's server pushed one notification's params.
  Pushed(Dynamic)
  /// The connection's client process ended.
  Lost
  /// The manager ended, so the worker goes too.
  Stopped
  /// The wait ran out.
  Idle
}

pub fn start(seams: Seams) -> Result(actor.Started(Nil), actor.StartError) {
  actor.new_with_initialiser(startup_timeout_ms, fn(self) {
    process.send(self, Tick)
    Ok(
      actor.initialised(State(seams, self, [], dict.new(), set.new(), []))
      |> actor.returning(Nil),
    )
  })
  |> actor.on_message(handle)
  |> actor.start
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Claim(worker, reply) ->
      actor.continue(grant(
        State(..state, waiting: list.append(state.waiting, [#(worker, reply)])),
      ))
    // A release also withdraws a claim the worker stopped waiting for.
    Release(worker) ->
      actor.continue(grant(
        State(
          ..state,
          busy: set.delete(state.busy, worker),
          waiting: list.filter(state.waiting, fn(entry) { entry.0 != worker }),
        ),
      ))
    Tick -> tick(state)
  }
}

/// Hand free leases to the longest-waiting workers.
fn grant(state: State) -> State {
  case state.waiting, set.size(state.busy) < max_network_leases {
    [#(worker, reply), ..rest], True ->
      case process.is_alive(worker) {
        True -> {
          process.send(reply, Nil)
          grant(
            State(..state, busy: set.insert(state.busy, worker), waiting: rest),
          )
        }
        False -> grant(State(..state, waiting: rest))
      }
    _, _ -> state
  }
}

fn tick(state: State) -> actor.Next(State, Message) {
  let workers =
    dict.filter(state.workers, fn(_, worker) { process.is_alive(worker.pid) })
  let state = reconcile(State(..state, workers: workers))
  let _ = process.send_after(state.self, albedo_clock.delay_ms(tick_ms), Tick)
  let busy =
    state.busy |> set.to_list |> list.filter(process.is_alive) |> set.from_list
  actor.continue(grant(State(..state, busy: busy)))
}

/// Start and stop workers for the pairs the settings and sessions ask for. A
/// failed read changes nothing: live listeners stay up rather than being
/// stopped on a guess.
fn reconcile(state: State) -> State {
  case state.seams.config() {
    Error(_) -> state
    Ok(config) -> {
      let state = State(..state, refused: report(state.refused, config.refused))
      case config.servers, dict.is_empty(state.workers) {
        // Nothing asks for a channel and nothing listens, so the session list
        // would only confirm that. The next tick rereads the configuration,
        // which is where a newly flagged server appears.
        [], True -> state
        _, _ ->
          case state.seams.sessions() {
            Error(_) -> state
            Ok(sessions) -> apply(state, wanted(config, sessions))
          }
      }
    }
  }
}

/// Report the servers that ask for a channel they cannot have, once per
/// change rather than once per tick, and remember what was reported.
fn report(
  reported: List(#(String, String)),
  refused: List(#(String, String)),
) -> List(#(String, String)) {
  case reported == refused {
    True -> reported
    False -> {
      list.each(refused, fn(note) {
        log.warning("MCP channel server " <> note.0 <> ": " <> note.1)
      })
      refused
    }
  }
}

fn wanted(
  config: Config,
  sessions: List(String),
) -> Dict(Pair, #(Server, Int)) {
  list.fold(sessions, dict.new(), fn(wanted, session) {
    list.fold(config.servers, wanted, fn(wanted, server) {
      dict.insert(wanted, #(session, server.name), #(server, config.debounce_ms))
    })
  })
}

fn apply(state: State, wanted: Dict(Pair, #(Server, Int))) -> State {
  let workers =
    list.fold(dict.to_list(state.workers), dict.new(), fn(workers, entry) {
      let #(pair, worker) = entry
      case dict.get(wanted, pair) {
        Error(Nil) -> {
          process.send(worker.tell, Stop)
          workers
        }
        Ok(#(server, debounce_ms)) ->
          keep(workers, pair, worker, server, debounce_ms)
      }
    })
  let workers =
    dict.fold(wanted, workers, fn(workers, pair, want) {
      case dict.has_key(workers, pair) {
        True -> workers
        False ->
          case spawn_worker(state, pair, want) {
            Ok(worker) -> dict.insert(workers, pair, worker)
            Error(Nil) -> workers
          }
      }
    })
  State(..state, workers: workers)
}

fn keep(
  workers: Dict(Pair, Worker),
  pair: Pair,
  worker: Worker,
  server: Server,
  debounce_ms: Int,
) -> Dict(Pair, Worker) {
  let sent = Sent(server.fingerprint, debounce_ms)
  case sent == worker.sent {
    True -> dict.insert(workers, pair, worker)
    False -> {
      process.send(worker.tell, Keep(server, debounce_ms))
      dict.insert(workers, pair, Worker(..worker, sent: sent))
    }
  }
}

fn spawn_worker(
  state: State,
  pair: Pair,
  want: #(Server, Int),
) -> Result(Worker, Nil) {
  let #(server, debounce_ms) = want
  let State(seams:, self: manager, ..) = state
  let keeper = process.self()
  let started = process.new_subject()
  let pid =
    process.spawn(fn() {
      let wake = process.new_subject()
      let pushed = process.new_subject()
      process.send(started, wake)
      let _ =
        albedo_protect.attempt(fn() {
          let context =
            Context(seams, manager, process.monitor(keeper), pair, wake, pushed)
          step(context, server, debounce_ms, due())
        })
      Nil
    })
  case process.receive(started, startup_timeout_ms) {
    Ok(wake) -> Ok(Worker(pid, wake, Sent(server.fingerprint, debounce_ms)))
    // The worker is linked to the manager, so killing it here leaves nothing
    // behind: without this it would listen beside the worker that replaces it.
    Error(Nil) -> {
      process.kill(pid)
      Error(Nil)
    }
  }
}

/// Keep this pair's listener until the manager stops it: open the server,
/// register the callback, and wait for what the manager or the connection has
/// to say next.
fn step(context: Context, server: Server, debounce_ms: Int, held: Held) -> Nil {
  case held {
    Waiting(failures, retry_at) ->
      case await(context, None, Some(retry_wait(retry_at))) {
        Told(Keep(next, ms)) -> step(context, next, ms, open(context, next, 0))
        Told(Stop) | Stopped -> Nil
        // No connection is open, so no event waits to be posted: one an ended
        // connection carried is dropped, as the contract replays nothing.
        Pushed(_) ->
          step(context, server, debounce_ms, Waiting(failures, retry_at))
        Lost | Idle ->
          step(context, server, debounce_ms, open(context, server, failures))
      }
    Unarmed(fingerprint) ->
      case await(context, None, None) {
        Told(Keep(next, ms)) ->
          case next.fingerprint == fingerprint {
            True -> step(context, next, ms, Unarmed(fingerprint))
            False -> step(context, next, ms, open(context, next, 0))
          }
        Told(Stop) | Stopped -> Nil
        Pushed(_) | Lost | Idle ->
          step(context, server, debounce_ms, Unarmed(fingerprint))
      }
    Armed(connection) ->
      case await(context, Some(connection), None) {
        Told(Stop) | Stopped -> close(connection)
        Told(Keep(next, ms)) ->
          // The callback reads no configuration, so a changed quiet window
          // needs no rearm; a changed definition does need a new connection.
          case next.fingerprint == connection.fingerprint {
            True -> step(context, next, ms, Armed(connection))
            False -> {
              close(connection)
              step(context, next, ms, open(context, next, 0))
            }
          }
        Pushed(params) -> {
          deliver(context, server.name, debounce_ms, params)
          step(context, server, debounce_ms, Armed(connection))
        }
        // A connection that ended is opened again after one backoff step, so
        // a server that keeps dropping it cannot spin the worker.
        Lost -> step(context, server, debounce_ms, retrying(1))
        Idle -> step(context, server, debounce_ms, Armed(connection))
      }
  }
}

/// Open `server`'s client under a lease, and register the callback a pushed
/// event reaches. A server that opens without declaring the capability is
/// closed and not asked again until its configuration changes; one that does
/// not open is retried with a bounded backoff.
fn open(context: Context, server: Server, failures: Int) -> Held {
  case leased(context.manager, fn() { context.seams.open(server) }) {
    // No lease came in time: nothing was opened, and the next attempt waits
    // the backoff so a busy daemon is not asked again at once.
    Error(Nil) -> retrying(failures + 1)
    Ok(Error(reason)) -> {
      log.warning(
        "MCP channel server " <> server.name <> " did not open: " <> reason,
      )
      retrying(failures + 1)
    }
    Ok(Ok(opened)) ->
      case opened.channel {
        False -> {
          log.warning(
            "MCP server "
            <> server.name
            <> " asks for its channel but declared no channel capability",
          )
          opened.close()
          Unarmed(server.fingerprint)
        }
        True -> {
          let connection =
            Connected(
              server.fingerprint,
              process.monitor(opened.pid),
              opened.listen,
              opened.close,
            )
          arm(connection, context)
          Armed(connection)
        }
      }
  }
}

/// Register the callback each pushed event reaches. It only sends, so the
/// client's own loop never waits on the inbox; the worker posts what it
/// receives, one event at a time, in the order the server pushed them.
fn arm(connection: Connected, context: Context) -> Nil {
  connection.listen(fn(params) { process.send(context.pushed, params) })
}

/// Post one pushed event, bounded and formatted by `channels_wire`, into the
/// session's inbox. An event with nothing to read, or one that arrives after
/// the session stopped taking events, is dropped and logged.
fn deliver(
  context: Context,
  server: String,
  debounce_ms: Int,
  params: Dynamic,
) -> Nil {
  let #(session, _) = context.pair
  case channels_wire.decode(server, params) {
    Error(refusal) ->
      log.warning(
        "MCP channel event from "
        <> server
        <> " was dropped: "
        <> channels_wire.refusal_text(refusal),
      )
    Ok(body) ->
      case context.seams.standing(session) {
        Listening -> post(context, session, server, debounce_ms, body)
        // A connection the manager is about to stop may still push one more.
        Suspended | Ended -> Nil
      }
  }
}

fn post(
  context: Context,
  session: String,
  server: String,
  debounce_ms: Int,
  body: String,
) -> Nil {
  let group = "mcp-channel:" <> server
  let posted =
    context.seams.post(Post(
      session: session,
      group: group,
      input: input.Input(
        to: session,
        // The server, not a person, sent this: it is external conversation.
        from: input.Outside("mcp"),
        kind: letter.Event,
        text: body,
        display: body,
        delivery: letter.AfterTurn,
        key: input.Filed(event_key(), group),
      ),
      debounce_ms: debounce_ms,
    ))
  case posted {
    Ok(_) -> Nil
    Error(reason) ->
      log.warning(
        "MCP channel event from " <> server <> " was not posted: " <> reason,
      )
  }
}

/// Wait for the manager's next word, the connection's end, or the manager's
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
    |> process.select_specific_monitor(context.keeper, fn(_) { Stopped })
  let selector = case connection {
    Some(connection) ->
      selector
      |> process.select_specific_monitor(connection.monitor, fn(_) { Lost })
    None -> selector
  }
  case timeout {
    Some(ms) ->
      process.selector_receive(selector, int.max(ms, 0)) |> result.unwrap(Idle)
    None -> process.selector_receive_forever(selector)
  }
}

/// Run one open while holding a manager lease. Error when no lease came in
/// time, so the open did not run.
fn leased(manager: Subject(Message), run: fn() -> a) -> Result(a, Nil) {
  let worker = process.self()
  let claim = Claim(worker, _)
  case
    actor_call.try_call(manager, albedo_clock.delay_ms(claim_timeout_ms), claim)
  {
    Ok(Nil) -> {
      let value = run()
      process.send(manager, Release(worker))
      Ok(value)
    }
    Error(_) -> {
      // Claim and withdrawal share this sender's mailbox ordering.
      process.send(manager, Release(worker))
      Error(Nil)
    }
  }
}

fn close(connection: Connected) -> Nil {
  connection.close()
}

/// A worker's first state: its first open is due at once. The monotonic clock
/// can be negative, so "now" is read rather than written as zero.
fn due() -> Held {
  Waiting(0, albedo_clock.monotonic_ms())
}

fn retrying(failures: Int) -> Held {
  Waiting(
    failures,
    albedo_clock.monotonic_ms() + albedo_clock.delay_ms(retry_delay(failures)),
  )
}

fn retry_wait(retry_at: Int) -> Int {
  int.max(0, retry_at - albedo_clock.monotonic_ms())
}

/// The wait before the next open: one second after the first failure, then
/// doubling, up to a minute.
fn retry_delay(failures: Int) -> Int {
  retry_backoff(int.min(int.max(failures - 1, 0), 6), retry_first_ms)
}

fn retry_backoff(steps: Int, delay: Int) -> Int {
  case steps <= 0 {
    True -> int.min(delay, retry_limit_ms)
    False -> retry_backoff(steps - 1, delay * 2)
  }
}
