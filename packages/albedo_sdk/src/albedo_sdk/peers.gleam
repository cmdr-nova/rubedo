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
  Key(id: String)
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
  Key("discord.memory")
}

pub fn discord_gateway() -> Key(DiscordGateway) {
  Key("discord.gateway")
}

pub opaque type Peers {
  Peers(
    register: fn(String, Dynamic) -> Result(Nil, String),
    lookup: fn(String) -> Option(Dynamic),
    scope: fn(String) -> Peers,
    retain: fn(List(String)) -> Nil,
  )
}

type Entry {
  Entry(owner: String, value: Dynamic)
}

type Message {
  Register(owner: String, id: String, value: Dynamic, reply: Subject(Nil))
  Lookup(id: String, reply: Subject(Option(Dynamic)))
  Retain(active: List(String), reply: Subject(Nil))
  Stop(reply: Subject(Nil))
}

/// Start an unnamed runtime peer registry actor and return its stop callback.
pub fn start() -> Result(#(Peers, fn() -> Nil), String) {
  let started =
    actor.new(dict.new())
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
    register: fn(id, value) {
      case process.is_alive(pid) {
        True -> {
          process.call(subject, 5000, Register(owner, id, value, _))
          Ok(Nil)
        }
        False -> Error("peer registry stopped")
      }
    },
    lookup: fn(id) {
      case process.is_alive(pid) {
        True -> process.call(subject, 5000, Lookup(id, _))
        False -> None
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

fn handle(
  state: Dict(String, Entry),
  message: Message,
) -> actor.Next(Dict(String, Entry), Message) {
  case message {
    Register(owner:, id:, value:, reply:) -> {
      process.send(reply, Nil)
      actor.continue(dict.insert(state, id, Entry(owner:, value:)))
    }
    Lookup(id:, reply:) -> {
      let found = case dict.get(state, id) {
        Ok(entry) -> Some(entry.value)
        Error(Nil) -> None
      }
      process.send(reply, found)
      actor.continue(state)
    }
    Retain(active:, reply:) -> {
      let kept =
        dict.filter(state, fn(_, entry) { list.contains(active, entry.owner) })
      process.send(reply, Nil)
      actor.continue(kept)
    }
    Stop(reply:) -> {
      process.send(reply, Nil)
      actor.stop()
    }
  }
}

/// An empty peer registry whose registrations fail and lookups find nothing.
pub fn empty() -> Peers {
  Peers(
    register: fn(_, _) { Error("peer registry is unavailable") },
    lookup: fn(_) { None },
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
      None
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
  peers.register(key.id, to_dynamic(service))
}

/// Look up a peer service registered under typed `key`.
pub fn lookup(peers: Peers, key: Key(service)) -> Option(service) {
  option.map(peers.lookup(key.id), from_dynamic)
}

@external(erlang, "gleam_stdlib", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn from_dynamic(value: Dynamic) -> a
