//// Typed service registration and discovery across installed extensions.
////
//// Extensions with the `Providers` capability register and look up peer
//// services by typed `Key` through `extension.Startup.peers` and
//// `host.Context.peers`. The daemon starts one unnamed actor per runtime, tags
//// each registration with the owner set by `scope`, and drops entries owned by
//// any extension removed during dependency or conflict quarantine via `retain`.

import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string

pub opaque type Key(service) {
  Key(id: String, publisher: String, consumers: List(String))
}

type KeySpec {
  KeySpec(id: String, publisher: String, consumers: List(String))
}

fn spec(key: Key(service)) -> KeySpec {
  KeySpec(key.id, key.publisher, key.consumers)
}

/// Availability of a peer service for the caller.
pub type Status(service) {
  Present(service)
  Starting
  Unavailable
  NotInstalled
}

/// Ingress payload passed from the Discord gateway to a listening memory peer.
pub type DiscordEvent {
  DiscordEvent(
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

/// Memory peer callbacks exposed to an ingress gateway extension.
pub type DiscordMemory {
  DiscordMemory(
    capture: fn(DiscordEvent) -> Result(Bool, String),
    wake: fn(String) -> Nil,
  )
}

/// Discord gateway callbacks exposed to a listening memory extension.
pub type DiscordGateway {
  DiscordGateway(
    attachment: fn(String) -> Result(#(Option(String), String), String),
    allowed: fn(String, String, String, String, String) -> Result(Bool, String),
    reply: fn(String, String, String, String, String) -> Result(Nil, String),
  )
}

pub fn discord_memory() -> Key(DiscordMemory) {
  Key("discord.memory", "honcho", ["discord"])
}

pub fn discord_gateway() -> Key(DiscordGateway) {
  Key("discord.gateway", "discord", ["honcho"])
}

pub opaque type Peers {
  Peers(
    register: fn(KeySpec, Dynamic) -> Result(Nil, String),
    lookup: fn(KeySpec) -> Status(Dynamic),
    scope: fn(String) -> Peers,
    retain: fn(List(String)) -> Nil,
  )
}

type Entry {
  Entry(owner: String, value: Dynamic)
}

type State {
  State(
    installed: List(String),
    active: List(String),
    settled: Bool,
    entries: Dict(String, Entry),
  )
}

type Message {
  Register(
    caller: String,
    scoped: Bool,
    key: KeySpec,
    value: Dynamic,
    reply: Subject(Result(Nil, String)),
  )
  LookupStatus(
    caller: String,
    scoped: Bool,
    key: KeySpec,
    reply: Subject(Status(Dynamic)),
  )
  Retain(active: List(String), reply: Subject(Nil))
  Stop(reply: Subject(Nil))
}

/// Start an unnamed runtime peer registry actor for `installed` extensions and
/// return its stop callback.
pub fn start(installed: List(String)) -> Result(#(Peers, fn() -> Nil), String) {
  let initial =
    State(installed:, active: installed, settled: False, entries: dict.new())
  let started =
    actor.new(initial)
    |> actor.on_message(handle)
    |> actor.start
    |> result.map_error(fn(err) {
      "could not start peer registry: " <> string.inspect(err)
    })
  use started <- result.map(started)
  let pid = started.pid
  let subject = started.data
  let root = make_root(pid, subject, "host", False)
  let stop = fn() {
    case process.is_alive(pid) {
      True -> process.call(subject, 5000, Stop)
      False -> Nil
    }
  }
  #(root, stop)
}

fn make_root(
  pid: Pid,
  subject: Subject(Message),
  owner: String,
  scoped: Bool,
) -> Peers {
  Peers(
    register: fn(key, value) {
      case process.is_alive(pid) {
        True ->
          process.call(subject, 5000, Register(owner, scoped, key, value, _))
        False -> Error("peer registry stopped")
      }
    },
    lookup: fn(key) {
      case process.is_alive(pid) {
        True -> process.call(subject, 5000, LookupStatus(owner, scoped, key, _))
        False -> Unavailable
      }
    },
    scope: fn(next_owner) {
      case scoped {
        True -> make_root(pid, subject, owner, True)
        False -> make_root(pid, subject, next_owner, True)
      }
    },
    retain: fn(active) {
      case scoped || !process.is_alive(pid) {
        True -> Nil
        False -> process.call(subject, 5000, Retain(active, _))
      }
    },
  )
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Register(caller:, scoped:, key:, value:, reply:) ->
      case
        scoped && caller == key.publisher && list.contains(state.active, caller)
      {
        True -> {
          process.send(reply, Ok(Nil))
          actor.continue(
            State(
              ..state,
              entries: dict.insert(state.entries, key.id, Entry(caller, value)),
            ),
          )
        }
        False -> {
          process.send(
            reply,
            Error(register_refusal(caller, scoped, key, state.active)),
          )
          actor.continue(state)
        }
      }
    LookupStatus(caller:, scoped:, key:, reply:) -> {
      let authorized =
        { !scoped && caller == "host" }
        || {
          list.contains(key.consumers, caller)
          && list.contains(state.active, caller)
        }
      let status = case authorized {
        False -> Unavailable
        True ->
          case dict.get(state.entries, key.id) {
            Ok(entry) -> Present(entry.value)
            Error(Nil) ->
              case
                list.contains(state.installed, key.publisher),
                state.settled
              {
                False, _ -> NotInstalled
                True, False -> Starting
                True, True -> Unavailable
              }
          }
      }
      process.send(reply, status)
      actor.continue(state)
    }
    Retain(active:, reply:) -> {
      let entries =
        dict.filter(state.entries, fn(_, entry) {
          list.contains(active, entry.owner)
        })
      process.send(reply, Nil)
      actor.continue(State(..state, active:, settled: True, entries:))
    }
    Stop(reply:) -> {
      process.send(reply, Nil)
      actor.stop()
    }
  }
}

fn register_refusal(
  caller: String,
  scoped: Bool,
  key: KeySpec,
  active: List(String),
) -> String {
  case scoped, caller == key.publisher, list.contains(active, caller) {
    False, _, _ -> "unscoped peer handle cannot register " <> key.id
    True, False, _ ->
      "extension "
      <> caller
      <> " cannot register peer service "
      <> key.id
      <> " owned by "
      <> key.publisher
    True, True, False ->
      "inactive extension " <> caller <> " cannot register " <> key.id
    True, True, True -> "cannot register " <> key.id
  }
}

/// An empty peer registry whose registrations fail and lookups find nothing.
pub fn empty() -> Peers {
  Peers(
    register: fn(_, _) { Error("peer registry is unavailable") },
    lookup: fn(_) { Unavailable },
    scope: fn(_) { empty() },
    retain: fn(_) { Nil },
  )
}

/// A gated stand-in for extensions that do not declare `Providers`.
pub fn denied(refusal: fn() -> String) -> Peers {
  Peers(
    register: fn(_, _) { Error(refusal()) },
    lookup: fn(_) {
      let _ = refusal()
      Unavailable
    },
    scope: fn(_) { denied(refusal) },
    retain: fn(_) { Nil },
  )
}

/// Scope `peers` to `owner` so registrations are attributed to that extension.
pub fn scope(peers: Peers, owner: String) -> Peers {
  peers.scope(owner)
}

/// Keep only registrations owned by extensions in `active`.
pub fn retain(peers: Peers, active: List(String)) -> Nil {
  peers.retain(active)
}

/// Register `service` under typed `key`.
pub fn register(
  peers: Peers,
  key: Key(service),
  service: service,
) -> Result(Nil, String) {
  peers.register(spec(key), to_dynamic(service))
}

/// Look up a peer service registered under typed `key`.
pub fn lookup(peers: Peers, key: Key(service)) -> Option(service) {
  case lookup_status(peers, key) {
    Present(service) -> Some(service)
    Starting | Unavailable | NotInstalled -> None
  }
}

/// Look up the availability status of a peer service under typed `key`.
pub fn lookup_status(peers: Peers, key: Key(service)) -> Status(service) {
  case peers.lookup(spec(key)) {
    Present(value) -> Present(from_dynamic(value))
    Starting -> Starting
    Unavailable -> Unavailable
    NotInstalled -> NotInstalled
  }
}

@external(erlang, "gleam_stdlib", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn from_dynamic(value: Dynamic) -> a
