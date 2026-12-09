//// Daemon-owned poll loops. One linked worker per (session, server) shares a
//// transport across its subscriptions and survives session/kernel idleness.
//// The manager reads which pairs are due once a tick and wakes their workers;
//// a worker with nothing due waits without reading storage. The store's
//// supervisor owner stops the manager before storage closes.

import albedo_clock
import albedo_ext_mcp/client
import albedo_ext_mcp/endpoint
import albedo_ext_mcp/events_config
import albedo_ext_mcp/events_ledger
import albedo_ext_mcp/events_wire
import albedo_ext_mcp/identity
import albedo_ext_mcp/leases.{type Leases}
import albedo_protect
import albedo_sdk/input
import albedo_sdk/kernel as sdk_kernel
import albedo_sdk/network_context
import albedo_sdk/storage
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid, type Subject}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result

const tick_ms = 1000

const startup_timeout_ms = 5000

/// How long a worker waits in the lease queue before leaving its poll due.
const claim_timeout_ms = 60_000

/// How long a worker with nothing due waits before it rereads its
/// subscriptions, so one whose subscriptions are gone closes its connection.
const idle_ms = 60_000

/// How long the manager waits before asking a suspended session's standing
/// again.
const suspended_ms = 60_000

/// How often every subscribed session's standing is asked, so an ended
/// session's paused subscriptions, which are never due, are removed too.
const sweep_ms = 600_000

/// Most network steps allowed at once, across every worker.
const max_network_leases = 8

/// The error a server answers when a request's mirrored headers no longer
/// match its `inputSchema`.
const header_mismatch = -32_020

type Message {
  Tick
  Claim(worker: Pid, reply: Subject(Nil))
  Release(worker: Pid)
}

pub type Host {
  Host(
    storage: storage.Storage,
    inbox: input.Inbox,
    deliverable: events_ledger.Deliverable,
    events: sdk_kernel.Events,
  )
}

/// Whether a session's subscriptions are polled.
pub type Standing {
  /// The session selects MCP and can take input.
  Polling
  /// Not polled for now: MCP is disabled for it, or it is moving.
  Suspended
  /// Closed for good: its subscriptions are removed.
  Ended
}

pub type Seams {
  Seams(
    config: fn(String) -> Result(events_config.Config, String),
    standing: fn(String) -> Standing,
    /// Post an event frame to a session's kernel, given the session, the
    /// frame's name, and its typed JSON payload: `sdk_kernel.Events.post`.
    post: fn(String, String, json.Json) -> Result(Nil, String),
  )
}

type State {
  State(
    host: Host,
    seams: Seams,
    self: Subject(Message),
    workers: Dict(Pair, Worker),
    /// The network leases its workers poll under.
    leases: Leases,
    /// Suspended sessions and the monotonic time their standing is next asked.
    suspended: Dict(String, Int),
    /// The monotonic time of the next sweep for ended sessions.
    sweep_at: Int,
  )
}

/// A (session, server) pair; each has at most one worker.
type Pair =
  #(String, String)

type Worker {
  Worker(pid: Pid, wake: Subject(Nil))
}

/// What a worker's loop keeps.
type Context {
  Context(
    host: Host,
    seams: Seams,
    manager: Subject(Message),
    pair: Pair,
    wake: Subject(Nil),
  )
}

/// A worker's persistent client with the descriptors it last listed.
type Connected {
  Connected(
    fingerprint: String,
    endpoint: endpoint.Endpoint,
    descriptors: List(events_wire.Descriptor),
    changed: Subject(Nil),
  )
}

pub fn start(
  host: Host,
  standing: fn(String) -> Standing,
) -> Result(actor.Started(Nil), actor.StartError) {
  start_with(host, Seams(events_config.read, standing, host.events.post))
}

/// Replace settings/selection reads and the kernel's frame posting, not the
/// poll or inbox, in in-process tests.
pub fn start_with(
  host: Host,
  seams: Seams,
) -> Result(actor.Started(Nil), actor.StartError) {
  actor.new_with_initialiser(startup_timeout_ms, fn(self) {
    process.send(self, Tick)
    Ok(
      actor.initialised(State(
        host,
        seams,
        self,
        dict.new(),
        leases.new(max_network_leases),
        dict.new(),
        albedo_clock.monotonic_ms(),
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
    Tick -> tick(state)
  }
}

fn tick(state: State) -> actor.Next(State, Message) {
  let workers =
    dict.filter(state.workers, fn(_, worker) { process.is_alive(worker.pid) })
  let now = albedo_clock.monotonic_ms()
  let suspended = dict.filter(state.suspended, fn(_, until) { until > now })
  // A failed read retains the live workers; each rereads before it polls.
  let due =
    events_ledger.due_pairs(state.host.storage, albedo_clock.system_ms())
    |> result.unwrap([])
  let state =
    list.fold(
      due,
      State(..state, workers: workers, suspended: suspended),
      wake_pair,
    )
  let state = sweep(state, now)
  let _timer = albedo_clock.send_after(state.self, tick_ms, Tick)
  actor.continue(State(..state, leases: leases.sweep(state.leases)))
}

fn sweep(state: State, now: Int) -> State {
  use <- bool.guard(when: now < state.sweep_at, return: state)
  let storage = state.host.storage
  events_ledger.sessions(storage)
  |> result.unwrap([])
  |> list.each(fn(session) {
    case state.seams.standing(session) {
      Ended -> {
        let _ended = events_ledger.end_session(storage, session)
        Nil
      }
      Polling | Suspended -> Nil
    }
  })
  State(..state, sweep_at: now + albedo_clock.delay_ms(sweep_ms))
}

/// Wake the due pair's worker, or start one if its session is polled.
fn wake_pair(state: State, pair: Pair) -> State {
  let #(session, _) = pair
  case dict.get(state.workers, pair), dict.has_key(state.suspended, session) {
    Ok(worker), _ -> {
      process.send(worker.wake, Nil)
      state
    }
    Error(Nil), True -> state
    Error(Nil), False ->
      case state.seams.standing(session) {
        Polling ->
          case spawn_worker(state, pair) {
            Ok(worker) ->
              State(..state, workers: dict.insert(state.workers, pair, worker))
            Error(Nil) -> state
          }
        Suspended ->
          State(
            ..state,
            suspended: dict.insert(
              state.suspended,
              session,
              albedo_clock.monotonic_ms() + albedo_clock.delay_ms(suspended_ms),
            ),
          )
        Ended -> {
          let _ended = events_ledger.end_session(state.host.storage, session)
          state
        }
      }
  }
}

fn spawn_worker(state: State, pair: Pair) -> Result(Worker, Nil) {
  let State(host:, seams:, self: manager, ..) = state
  let started = process.new_subject()
  let pid =
    network_context.spawn(fn() {
      let wake = process.new_subject()
      process.send(started, wake)
      let _completed =
        albedo_protect.attempt(fn() {
          loop(Context(host, seams, manager, pair, wake), None)
        })
      Nil
    })
  process.receive(started, startup_timeout_ms)
  |> result.map(Worker(pid, _))
}

/// Poll the pair's due subscriptions, then wait for the manager's next wake,
/// until none remain or the session is no longer polled.
fn loop(context: Context, held: Option(Connected)) -> Nil {
  let #(session, server) = context.pair
  case events_ledger.polling(context.host.storage, session, server) {
    Error(_) -> rest(context, held)
    Ok([]) -> close(held)
    Ok(subscriptions) ->
      case context.seams.standing(session) {
        Polling -> rest(context, pass(context, subscriptions, held))
        Suspended | Ended -> close(held)
      }
  }
}

fn rest(context: Context, held: Option(Connected)) -> Nil {
  let _woke = process.receive(context.wake, albedo_clock.delay_ms(idle_ms))
  drain(context.wake)
  loop(context, held)
}

/// Wakes that arrived during a pass ask for one more pass, not one each.
fn drain(wake: Subject(Nil)) -> Nil {
  case process.receive(wake, 0) {
    Ok(Nil) -> drain(wake)
    Error(Nil) -> Nil
  }
}

/// Run one network step while holding a manager lease. Error when no lease
/// came in time, so the step did not run.
fn leased(manager: Subject(Message), run: fn() -> a) -> Result(a, Nil) {
  leases.hold(manager, Claim, Release, claim_timeout_ms, run)
}

fn close(held: Option(Connected)) -> Nil {
  case held {
    Some(connection) -> endpoint.close(connection.endpoint)
    None -> Nil
  }
}

fn pass(
  context: Context,
  subscriptions: List(events_ledger.Subscription),
  held: Option(Connected),
) -> Option(Connected) {
  let #(_, server) = context.pair
  let due =
    list.filter(subscriptions, fn(sub) {
      sub.next_at <= albedo_clock.system_ms()
    })
  case due {
    [] -> held
    _ ->
      case context.seams.config(server) {
        Error(reason) -> {
          fail(context.host, due, client.Lost(reason))
          close(held)
          None
        }
        Ok(config) -> poll_due(context, config, due, held)
      }
  }
}

/// Poll the due subscriptions whose saved fingerprint still matches `config`.
fn poll_due(
  context: Context,
  config: events_config.Config,
  due: List(events_ledger.Subscription),
  held: Option(Connected),
) -> Option(Connected) {
  let #(_, server) = context.pair
  let #(matching, stale) =
    list.partition(due, fn(sub) { sub.fingerprint == config.fingerprint })
  fail(context.host, stale, client.Invalid(events_ledger.configuration_changed))
  case matching {
    [] -> held
    _ -> {
      let names = list.map(matching, fn(sub) { sub.name })
      case
        leased(context.manager, fn() {
          connect(context, server, config, held, names)
        })
      {
        Error(Nil) -> held
        Ok(Error(failure)) -> {
          fail(context.host, matching, failure)
          None
        }
        Ok(Ok(connection)) -> poll_each(context, connection, matching)
      }
    }
  }
}

/// Poll each subscription under its own lease, so a pair with many due
/// subscriptions or a slow server takes turns with the other pairs. What a
/// missing lease or a lost connection leaves unpolled stays due.
fn poll_each(
  context: Context,
  connection: Connected,
  subscriptions: List(events_ledger.Subscription),
) -> Option(Connected) {
  case subscriptions {
    [] -> Some(connection)
    [sub, ..later] ->
      case leased(context.manager, fn() { poll(context, connection, sub) }) {
        Error(Nil) -> Some(connection)
        Ok(None) -> None
        Ok(Some(connection)) -> poll_each(context, connection, later)
      }
  }
}

/// Reuse the held connection when its configuration and process are current,
/// refreshing descriptors if the server changed them or one is missing.
fn connect(
  context: Context,
  server: String,
  config: events_config.Config,
  held: Option(Connected),
  names: List(String),
) -> Result(Connected, client.Failure) {
  case held {
    Some(connection) if connection.fingerprint == config.fingerprint ->
      case process.is_alive(endpoint.pid(connection.endpoint)) {
        True -> refresh_if_stale(connection, names)
        False -> open(context, server, config)
      }
    _ -> {
      close(held)
      open(context, server, config)
    }
  }
}

fn refresh_if_stale(
  connection: Connected,
  names: List(String),
) -> Result(Connected, client.Failure) {
  let changed = process.receive(connection.changed, 0) == Ok(Nil)
  let missing =
    list.any(names, fn(name) {
      !list.any(connection.descriptors, fn(event) { event.name == name })
    })
  case changed || missing {
    True -> refresh(connection)
    False -> Ok(connection)
  }
}

fn open(
  context: Context,
  server: String,
  config: events_config.Config,
) -> Result(Connected, client.Failure) {
  let session = identity.of(context.host.storage, context.pair.0)
  use opened <- result.try(events_config.open(server, config, session))
  let changed = process.new_subject()
  arm_changes(opened, changed)
  case events_wire.list(opened.client, opened.call_timeout) {
    Ok(descriptors) ->
      Ok(Connected(config.fingerprint, opened, descriptors, changed))
    Error(failure) -> {
      endpoint.close(opened)
      Error(failure)
    }
  }
}

fn arm_changes(opened: endpoint.Endpoint, changed: Subject(Nil)) -> Nil {
  client.on_events_change(opened.client, fn() { process.send(changed, Nil) })
}

/// Lists the descriptors again. A failure closes the connection.
fn refresh(connection: Connected) -> Result(Connected, client.Failure) {
  let opened = connection.endpoint
  arm_changes(opened, connection.changed)
  case events_wire.list(opened.client, opened.call_timeout) {
    Ok(descriptors) -> Ok(Connected(..connection, descriptors: descriptors))
    Error(failure) -> {
      endpoint.close(opened)
      Error(failure)
    }
  }
}

/// Poll one subscription and record the outcome. Returns the connection to
/// keep using, or None when it had to be closed.
fn poll(
  context: Context,
  connection: Connected,
  sub: events_ledger.Subscription,
) -> Option(Connected) {
  case request(connection, sub) {
    // The server's mirrored headers changed: list again and ask once more.
    Error(client.Rejected(code, _) as refused) if code == header_mismatch ->
      case refresh(connection) {
        Ok(fresh) -> {
          settle(context, sub, request(fresh, sub))
          Some(fresh)
        }
        Error(_) -> {
          fail(context.host, [sub], refused)
          None
        }
      }
    outcome -> {
      settle(context, sub, outcome)
      Some(connection)
    }
  }
}

fn request(
  connection: Connected,
  sub: events_ledger.Subscription,
) -> Result(events_wire.Batch, client.Failure) {
  use descriptor <- result.try(
    list.find(connection.descriptors, fn(event) { event.name == sub.name })
    |> result.replace_error(client.Rejected(
      -32_023,
      "event type is no longer offered",
    )),
  )
  use arguments <- result.try(
    json_arguments(sub.arguments)
    |> result.replace_error(client.Invalid(
      "saved subscription arguments are invalid",
    )),
  )
  events_wire.poll(
    connection.endpoint.client,
    descriptor,
    arguments,
    sub.cursor,
    sub.max_age_ms,
    connection.endpoint.call_timeout,
  )
}

/// Accept a polled batch only if the session is still polled; the poll may
/// have outlived a close or a disabled extension.
fn settle(
  context: Context,
  sub: events_ledger.Subscription,
  outcome: Result(events_wire.Batch, client.Failure),
) -> Nil {
  let host = context.host
  case outcome {
    Error(failure) -> fail(host, [sub], failure)
    Ok(batch) ->
      case context.seams.standing(sub.session) {
        Suspended | Ended -> Nil
        Polling ->
          case
            events_ledger.accept(
              host.storage,
              host.inbox,
              host.deliverable,
              sub,
              batch,
            )
          {
            Ok(events_ledger.Handled) -> Nil
            Ok(events_ledger.Dispatch(payload)) ->
              dispatch(context, sub, payload)
            Error(reason) -> fail(host, [sub], client.Lost(reason))
          }
      }
  }
}

/// Hand a filtered subscription's batch to the session's kernel, which runs
/// the filter and answers with `decide` through its own routes.
///
/// The post first asks the session to attach a kernel, booting one when it
/// keeps none, so an idle or restarted session still runs its filter. Only the
/// kernel itself can report its filter lost: it answers `mcp_events.filter_lost`
/// when it has no filter and no saved source to rebuild one from, which pauses
/// the subscription. Failing to get a kernel at all (a boot error, a session
/// that is ending, an unreachable actor) is transient, so the held batch
/// retries through the ledger's ordinary backoff instead of pausing.
fn dispatch(
  context: Context,
  sub: events_ledger.Subscription,
  payload: json.Json,
) -> Nil {
  let host = context.host
  case context.seams.post(sub.session, "mcp_event_batch", payload) {
    Ok(Nil) -> Nil
    Error(reason) -> {
      let _retried =
        events_ledger.retry(
          host.storage,
          sub,
          "the kernel could not take the batch: " <> reason,
        )
      Nil
    }
  }
}

fn fail(
  host: Host,
  subscriptions: List(events_ledger.Subscription),
  failure: client.Failure,
) -> Nil {
  list.each(subscriptions, fn(sub) {
    let _recorded = events_ledger.fail(host.storage, host.inbox, sub, failure)
    Nil
  })
}

fn json_arguments(text: String) -> Result(Dynamic, json.DecodeError) {
  json.parse(text, decode.dynamic)
}
