//// Typed service registration and discovery across installed extensions.
////
//// Extensions with the `Providers` capability register and look up peer
//// services by typed `Key` through `extension.Startup.peers` and
//// `host.Context.peers`. The daemon starts one unnamed actor per runtime and
//// tags each registration with the owner set by `scope`. Registrations made
//// during startup stay staged, and lookups report `Starting`, until the host
//// calls `retain` with the extensions that survived quarantine. Only then do
//// the survivors' services become visible, so no consumer can obtain a
//// callback from a publisher that later fails startup.

import albedo_bytes/term
import albedo_process
import albedo_process/actor_call
import albedo_sdk/release_queue
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result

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

/// Whether the caller's own extension survived startup. `Pending` until the
/// host settles the active set (or while the registry does not answer),
/// `Inactive` once it was quarantined or the registry stopped.
pub type Settlement {
  Pending
  Active
  Inactive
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
    /// Reads the peer's settings and answers the capture for one message.
    /// Discord calls it before taking its writer, because settings are read
    /// under the settings lock, and runs the answer inside its write
    /// transaction. The answer must not read settings.
    prepare: fn() -> fn(DiscordEvent) -> Result(Bool, String),
    wake: fn(String) -> Nil,
  )
}

/// Why a `DiscordGateway.reply` failed.
pub type ReplyFailure {
  /// Nothing reached Discord: the bot is offline or not yet connected, its
  /// credentials changed, or its manager did not answer. Safe to retry.
  NotSent(reason: String)
  /// A send began, so Discord may have published some of the answer.
  MaybeSent(reason: String)
}

/// Discord gateway callbacks exposed to a listening memory extension.
pub type DiscordGateway {
  DiscordGateway(
    attachment: fn(String) -> Result(#(Option(String), String), String),
    allowed: fn(String, String, String, String, String) -> Result(Bool, String),
    reply: fn(String, String, String, String, String) ->
      Result(Nil, ReplyFailure),
  )
}

pub fn discord_memory() -> Key(DiscordMemory) {
  Key("discord.memory", "honcho", ["discord"])
}

pub fn discord_gateway() -> Key(DiscordGateway) {
  Key("discord.gateway", "discord", ["honcho"])
}

/// Configured MCP's daemon listeners, as `editor-mcp` tells them of a session
/// whose editor's servers it prepared.
pub type McpListeners {
  McpListeners(
    /// The session prepared with its editor's servers, which may no longer
    /// be the ones its Events subscriptions hold open.
    editor_changed: fn(String) -> Nil,
  )
}

pub fn mcp_listeners() -> Key(McpListeners) {
  Key("mcp.listeners", "mcp", ["editor-mcp"])
}

/// A host-only inventory callback attributed to its publishing extension.
/// Registration follows the existing startup settlement and quarantine rules.
pub fn release_queue(publisher: String) -> Key(release_queue.Observer) {
  Key("release.queue." <> publisher, publisher, [])
}

/// A separately supervised part of an extension's host-only inventory.
pub fn release_queue_part(
  publisher: String,
  part: String,
) -> Key(release_queue.Observer) {
  Key("release.queue." <> publisher <> "." <> part, publisher, [])
}

pub opaque type Peers {
  Peers(
    register: fn(KeySpec, Dynamic) -> Result(Nil, String),
    lookup: fn(KeySpec) -> Status(Dynamic),
    settlement: fn() -> Settlement,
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
    /// Registrations made before `retain` settles the active set.
    staged: Dict(String, Entry),
    /// Registrations visible to lookups.
    entries: Dict(String, Entry),
  )
}

/// How long a peer registry call may wait for the actor.
const call_timeout = 5000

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
  Settle(caller: String, scoped: Bool, reply: Subject(Settlement))
  Retain(active: List(String), reply: Subject(Nil))
  Stop(reply: Subject(Nil))
}

/// Start an unnamed runtime peer registry actor for `installed` extensions and
/// return its stop callback.
pub fn start(installed: List(String)) -> Result(#(Peers, fn() -> Nil), String) {
  let initial =
    State(
      installed:,
      active: installed,
      settled: False,
      staged: dict.new(),
      entries: dict.new(),
    )
  let started =
    actor.new(initial)
    |> actor.on_message(handle)
    |> actor.start
    |> result.map_error(fn(err) {
      "could not start peer registry: "
      <> albedo_process.describe_start_error(err)
    })
  use started <- result.map(started)
  let subject = started.data
  let root = make_root(subject, "host", False)
  let stop = fn() {
    let _stopped = actor_call.try_call(subject, call_timeout, Stop)
    Nil
  }
  #(root, stop)
}

// Calls go through `actor_call` so a registry that stops concurrently yields a
// refusal instead of panicking the caller.
fn make_root(subject: Subject(Message), owner: String, scoped: Bool) -> Peers {
  Peers(
    register: fn(key, value) {
      register_peer(subject, owner, scoped, key, value)
    },
    lookup: fn(key) {
      case
        actor_call.try_call(subject, call_timeout, LookupStatus(
          owner,
          scoped,
          key,
          _,
        ))
      {
        Ok(status) -> status
        Error(_) -> Unavailable
      }
    },
    settlement: fn() {
      case
        actor_call.try_call(subject, call_timeout, Settle(owner, scoped, _))
      {
        Ok(settlement) -> settlement
        Error(actor_call.TimedOut) -> Pending
        Error(actor_call.CalleeDown) -> Inactive
      }
    },
    scope: fn(next_owner) {
      case scoped {
        True -> make_root(subject, owner, True)
        False -> make_root(subject, next_owner, True)
      }
    },
    retain: fn(active) {
      case scoped {
        True -> Nil
        False -> {
          let _retained =
            actor_call.try_call(subject, call_timeout, Retain(active, _))
          Nil
        }
      }
    },
  )
}

fn register_peer(
  subject: Subject(Message),
  owner: String,
  scoped: Bool,
  key: KeySpec,
  value: Dynamic,
) -> Result(Nil, String) {
  case
    actor_call.try_call(subject, call_timeout, Register(
      owner,
      scoped,
      key,
      value,
      _,
    ))
  {
    Ok(outcome) -> outcome
    Error(actor_call.CalleeDown) -> Error("peer registry stopped")
    Error(actor_call.TimedOut) -> Error("peer registry timed out")
  }
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Register(caller:, scoped:, key:, value:, reply:) ->
      handle_register(state, caller, scoped, key, value, reply)
    LookupStatus(caller:, scoped:, key:, reply:) -> {
      let status = lookup_peer_status(state, caller, scoped, key)
      process.send(reply, status)
      actor.continue(state)
    }
    Settle(caller:, scoped:, reply:) -> {
      let settlement = case state.settled {
        False -> Pending
        True ->
          case !scoped || list.contains(state.active, caller) {
            True -> Active
            False -> Inactive
          }
      }
      process.send(reply, settlement)
      actor.continue(state)
    }
    Retain(active:, reply:) -> {
      let entries =
        dict.merge(state.entries, state.staged)
        |> dict.filter(fn(_, entry) { list.contains(active, entry.owner) })
      process.send(reply, Nil)
      actor.continue(
        State(..state, active:, settled: True, staged: dict.new(), entries:),
      )
    }
    Stop(reply:) -> {
      process.send(reply, Nil)
      actor.stop()
    }
  }
}

fn handle_register(
  state: State,
  caller: String,
  scoped: Bool,
  key: KeySpec,
  value: Dynamic,
  reply: Subject(Result(Nil, String)),
) -> actor.Next(State, Message) {
  case
    scoped && caller == key.publisher && list.contains(state.active, caller)
  {
    True -> {
      let entry = Entry(caller, value)
      process.send(reply, Ok(Nil))
      actor.continue(case state.settled {
        False ->
          State(..state, staged: dict.insert(state.staged, key.id, entry))
        True ->
          State(..state, entries: dict.insert(state.entries, key.id, entry))
      })
    }
    False -> {
      process.send(
        reply,
        Error(register_refusal(caller, scoped, key, state.active)),
      )
      actor.continue(state)
    }
  }
}

fn lookup_peer_status(
  state: State,
  caller: String,
  scoped: Bool,
  key: KeySpec,
) -> Status(Dynamic) {
  let authorized =
    { !scoped && caller == "host" }
    || {
      list.contains(key.consumers, caller)
      && list.contains(state.active, caller)
    }
  use <- bool.guard(when: !authorized, return: Unavailable)
  case dict.get(state.entries, key.id) {
    Ok(entry) -> Present(entry.value)
    Error(Nil) ->
      case list.contains(state.installed, key.publisher), state.settled {
        False, _ -> NotInstalled
        True, False -> Starting
        True, True -> Unavailable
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
    settlement: fn() { Active },
    scope: fn(_) { empty() },
    retain: fn(_) { Nil },
  )
}

/// A gated stand-in for extensions that do not declare `Providers`.
pub fn denied(refusal: fn() -> String) -> Peers {
  Peers(
    register: fn(_, _) { Error(refusal()) },
    lookup: fn(_) {
      let _reason = refusal()
      Unavailable
    },
    settlement: fn() {
      let _reason = refusal()
      Inactive
    },
    scope: fn(_) { denied(refusal) },
    retain: fn(_) { Nil },
  )
}

/// Scope `peers` to `owner` so registrations are attributed to that extension.
pub fn scope(peers: Peers, owner: String) -> Peers {
  peers.scope(owner)
}

/// Whether the extension this handle is scoped to survived startup. Gate work
/// that acts on outside input, or relies on peers being final, on `Active`.
/// An unscoped host handle is `Active` once startup settles, and a registry-free
/// `empty()` handle always is.
pub fn settlement(peers: Peers) -> Settlement {
  peers.settlement()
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
  peers.register(spec(key), term.to_dynamic(service))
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
fn from_dynamic(value: Dynamic) -> a
