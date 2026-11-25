//// Daemon-owned poll loops. One linked worker per (session, server) shares a
//// transport across its subscriptions and survives session/kernel idleness.
//// The store's supervisor owner stops the manager before storage closes.

import albedo_clock
import albedo_ext_mcp/client
import albedo_ext_mcp/endpoint
import albedo_ext_mcp/events_config
import albedo_ext_mcp/events_ledger
import albedo_ext_mcp/events_wire
import albedo_process/actor_call
import albedo_protect
import albedo_sdk/input
import albedo_sdk/storage
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid, type Subject}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/set.{type Set}

const tick_ms = 1000

const startup_timeout_ms = 5000

const claim_timeout_ms = 5000

/// Most workers allowed to hold a network connection step at once.
const max_network_leases = 8

const configuration_changed =
  "MCP server configuration changed; unsubscribe and subscribe again"

type Message {
  Tick
  Claim(worker: Pid, reply: Subject(Bool))
  Release(worker: Pid)
}

pub type Host {
  Host(storage: storage.Storage, inbox: input.Inbox)
}

pub type Seams {
  Seams(
    config: fn(String) -> Result(events_config.Config, String),
    allowed: fn(String) -> Bool,
  )
}

type State {
  State(
    host: Host,
    seams: Seams,
    self: Subject(Message),
    workers: Dict(Pair, Pid),
    busy: Set(Pid),
  )
}

/// A (session, server) pair; each has at most one worker.
type Pair =
  #(String, String)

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
  allowed: fn(String) -> Bool,
) -> Result(actor.Started(Nil), actor.StartError) {
  start_with(host, Seams(events_config.read, allowed))
}

/// Replace settings/selection reads, not the poll or inbox, in in-process tests.
pub fn start_with(
  host: Host,
  seams: Seams,
) -> Result(actor.Started(Nil), actor.StartError) {
  actor.new_with_initialiser(startup_timeout_ms, fn(self) {
    process.send(self, Tick)
    Ok(
      actor.initialised(State(host, seams, self, dict.new(), set.new()))
      |> actor.returning(Nil),
    )
  })
  |> actor.on_message(handle)
  |> actor.start
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Claim(worker, reply) -> {
      let available =
        set.contains(state.busy, worker)
        || set.size(state.busy) < max_network_leases
      process.send(reply, available)
      actor.continue(case available {
        True -> State(..state, busy: set.insert(state.busy, worker))
        False -> state
      })
    }
    Release(worker) ->
      actor.continue(State(..state, busy: set.delete(state.busy, worker)))
    Tick -> tick(state)
  }
}

fn tick(state: State) -> actor.Next(State, Message) {
  let live = dict.filter(state.workers, fn(_, pid) { process.is_alive(pid) })
  // A failed read retains the live workers; each rereads before it polls.
  let pairs =
    events_ledger.active_pairs(state.host.storage) |> result.unwrap([])
  let workers =
    list.fold(pairs, live, fn(workers, pair) {
      case dict.has_key(workers, pair) {
        True -> workers
        False -> dict.insert(workers, pair, spawn_worker(state, pair))
      }
    })
  let _ = process.send_after(state.self, albedo_clock.delay_ms(tick_ms), Tick)
  let busy =
    state.busy |> set.to_list |> list.filter(process.is_alive) |> set.from_list
  actor.continue(State(..state, workers: workers, busy: busy))
}

fn spawn_worker(state: State, pair: Pair) -> Pid {
  let State(host:, seams:, self: manager, ..) = state
  process.spawn(fn() {
    let _ =
      albedo_protect.attempt(fn() { loop(host, seams, manager, pair, None) })
    Nil
  })
}

/// Poll the pair's active subscriptions until none remain.
fn loop(
  host: Host,
  seams: Seams,
  manager: Subject(Message),
  pair: Pair,
  held: Option(Connected),
) -> Nil {
  let #(session, server) = pair
  case events_ledger.polling(host.storage, session, server) {
    Error(_) -> {
      wait()
      loop(host, seams, manager, pair, held)
    }
    Ok([]) -> close(held)
    Ok(subscriptions) -> {
      let next = case seams.allowed(session) {
        False -> {
          close(held)
          None
        }
        True ->
          with_lease(manager, held, fn() {
            reconcile(host, seams, server, subscriptions, held)
          })
      }
      wait()
      loop(host, seams, manager, pair, next)
    }
  }
}

/// Run one network step while holding a manager lease, or keep `held` when no
/// lease is granted.
fn with_lease(
  manager: Subject(Message),
  held: Option(Connected),
  run: fn() -> Option(Connected),
) -> Option(Connected) {
  let worker = process.self()
  let claim = Claim(worker, _)
  case
    actor_call.try_call(manager, albedo_clock.delay_ms(claim_timeout_ms), claim)
  {
    Ok(True) -> {
      let next = run()
      process.send(manager, Release(worker))
      next
    }
    _ -> {
      // Claim and withdrawal share this sender's mailbox ordering.
      process.send(manager, Release(worker))
      held
    }
  }
}

fn wait() -> Nil {
  let _ = process.receive(process.new_subject(), albedo_clock.delay_ms(tick_ms))
  Nil
}

fn close(held: Option(Connected)) -> Nil {
  case held {
    Some(connection) -> endpoint.close(connection.endpoint)
    None -> Nil
  }
}

fn reconcile(
  host: Host,
  seams: Seams,
  server: String,
  subscriptions: List(events_ledger.Subscription),
  held: Option(Connected),
) -> Option(Connected) {
  let due =
    list.filter(subscriptions, fn(sub) {
      sub.next_at <= albedo_clock.system_ms()
    })
  case due {
    [] -> held
    _ ->
      case seams.config(server) {
        Error(reason) -> {
          fail(host, due, client.Lost(reason))
          close(held)
          None
        }
        Ok(config) -> poll_due(host, seams, server, config, due, held)
      }
  }
}

/// Poll the due subscriptions whose saved fingerprint still matches `config`.
fn poll_due(
  host: Host,
  seams: Seams,
  server: String,
  config: events_config.Config,
  due: List(events_ledger.Subscription),
  held: Option(Connected),
) -> Option(Connected) {
  let #(matching, stale) =
    list.partition(due, fn(sub) { sub.fingerprint == config.fingerprint })
  fail(host, stale, client.Invalid(configuration_changed))
  case matching {
    [] -> held
    _ -> {
      let names = list.map(matching, fn(sub) { sub.name })
      case connect(server, config, held, names) {
        Error(failure) -> {
          fail(host, matching, failure)
          None
        }
        Ok(connection) -> {
          list.each(matching, fn(sub) { poll(host, seams, connection, sub) })
          Some(connection)
        }
      }
    }
  }
}

/// Reuse the held connection when its configuration and process are current,
/// refreshing descriptors if the server changed them or one is missing.
fn connect(
  server: String,
  config: events_config.Config,
  held: Option(Connected),
  names: List(String),
) -> Result(Connected, client.Failure) {
  case held {
    Some(connection) if connection.fingerprint == config.fingerprint ->
      case process.is_alive(endpoint.pid(connection.endpoint)) {
        True -> refresh_if_stale(connection, names)
        False -> open(server, config)
      }
    _ -> {
      close(held)
      open(server, config)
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
  server: String,
  config: events_config.Config,
) -> Result(Connected, client.Failure) {
  use opened <- result.try(events_config.open(server, config))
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

fn poll(
  host: Host,
  seams: Seams,
  connection: Connected,
  sub: events_ledger.Subscription,
) -> Nil {
  let found =
    list.find(connection.descriptors, fn(event) { event.name == sub.name })
  case found, json_arguments(sub.arguments) {
    Error(_), _ ->
      fail(
        host,
        [sub],
        client.Rejected(-32_023, "event type is no longer offered"),
      )
    Ok(_), Error(_) ->
      fail(
        host,
        [sub],
        client.Invalid("saved subscription arguments are invalid"),
      )
    Ok(descriptor), Ok(arguments) -> {
      let polled =
        events_wire.poll(
          connection.endpoint.client,
          descriptor,
          arguments,
          sub.cursor,
          sub.max_age_ms,
          connection.endpoint.call_timeout,
        )
      case polled {
        Ok(batch) -> receive_batch(host, seams, sub, batch)
        Error(failure) -> fail(host, [sub], failure)
      }
    }
  }
}

/// Accept a polled batch only if the session still selects Events and the
/// server configuration is the one the subscription was saved against.
fn receive_batch(
  host: Host,
  seams: Seams,
  sub: events_ledger.Subscription,
  batch: events_wire.Batch,
) -> Nil {
  case seams.allowed(sub.session) {
    False -> Nil
    True ->
      case seams.config(sub.server) {
        Ok(config) if config.fingerprint == sub.fingerprint ->
          accept(host, sub, batch)
        Ok(_) -> fail(host, [sub], client.Invalid(configuration_changed))
        Error(reason) -> fail(host, [sub], client.Lost(reason))
      }
  }
}

fn accept(
  host: Host,
  sub: events_ledger.Subscription,
  batch: events_wire.Batch,
) -> Nil {
  case events_ledger.accept(host.storage, host.inbox, sub, batch) {
    Ok(_) -> Nil
    Error(reason) -> fail(host, [sub], client.Lost(reason))
  }
}

fn fail(
  host: Host,
  subscriptions: List(events_ledger.Subscription),
  failure: client.Failure,
) -> Nil {
  list.each(subscriptions, fn(sub) {
    let _ = events_ledger.fail(host.storage, sub, failure)
    Nil
  })
}

fn json_arguments(text: String) -> Result(Dynamic, json.DecodeError) {
  json.parse(text, decode.dynamic)
}
