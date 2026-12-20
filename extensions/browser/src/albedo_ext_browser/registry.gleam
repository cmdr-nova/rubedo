//// Which browsers a session's kernel registered for the web client to
//// watch (robot-docs/browser-view.md).
////
//// The extension's startup spawns one process per daemon and hands its
//// subject to the routes and the service, so no process-wide name is claimed.
//// A session's kernel registers a browser-level CDP endpoint through the
//// `browser` host route, and the service's view route reads it back for the
//// WebSocket relay. The endpoint never leaves the daemon, and a session holds
//// at most `per_session_limit` browsers.

import albedo_process/actor_call
import albedo_sdk/network_context
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{type Option}
import gleam/result

/// Browsers one session may have registered at once.
const per_session_limit = 8

/// What a session's kernel registered: the endpoint is the daemon's own
/// business, so it stays out of `Public`.
pub type Record {
  Record(
    id: String,
    endpoint: String,
    owned: Bool,
    headless: Option(Bool),
    registered_at: Int,
  )
}

/// What a client is told about a registered browser.
pub type Public {
  Public(id: String, owned: Bool, registered_at: Int)
}

pub type Error {
  /// The session already has `per_session_limit` browsers.
  Full
  /// The registry process did not answer.
  Unavailable
}

type Message {
  Register(session: String, record: Record, reply: Subject(Result(Nil, Error)))
  Unregister(session: String, id: String)
  Listing(session: String, reply: Subject(List(Public)))
  Lookup(session: String, id: String, reply: Subject(Result(String, Nil)))
  Sessions(reply: Subject(List(String)))
  Touch(session: String, id: String, at: Int)
  LastInput(session: String, id: String, reply: Subject(Option(Int)))
}

pub opaque type Registry {
  Registry(subject: Subject(Message))
}

type State {
  State(
    by_session: Dict(String, List(Record)),
    /// When a person last gave input in each browser's view, in monotonic ms,
    /// by session and browser id.
    inputs: Dict(#(String, String), Int),
  )
}

/// The daemon's registry, owned by the extension's startup for its lifetime.
///
/// The process creates its own subject and hands it back: a subject made by
/// the caller would deliver every call to the caller's mailbox instead of the
/// registry's, which answers nothing and logs the message as unexpected.
pub fn start() -> Result(Registry, Nil) {
  let ready = process.new_subject()
  let _pid =
    network_context.spawn_unlinked(fn() {
      let subject = process.new_subject()
      process.send(ready, Ok(subject))
      loop(State(dict.new(), dict.new()), subject)
    })
  case
    process.new_selector()
    |> process.select(ready)
    |> process.selector_receive(5000)
  {
    Ok(Ok(subject)) -> Ok(Registry(subject))
    _ -> Error(Nil)
  }
}

/// Keeps `record` for `session`, newest first.
pub fn register(
  registry: Registry,
  session: String,
  record: Record,
) -> Result(Nil, Error) {
  let Registry(subject) = registry
  case
    actor_call.try_call(subject, 5000, fn(reply) {
      Register(session, record, reply)
    })
  {
    Ok(outcome) -> outcome
    Error(_) -> Error(Unavailable)
  }
}

/// Forgets one browser of a session, or nothing when it is already gone.
pub fn unregister(registry: Registry, session: String, id: String) -> Nil {
  let Registry(subject) = registry
  process.send(subject, Unregister(session, id))
  Nil
}

/// The session's registered browsers, newest first.
pub fn browsers(registry: Registry, session: String) -> List(Public) {
  let Registry(subject) = registry
  case
    actor_call.try_call(subject, 2000, fn(reply) { Listing(session, reply) })
  {
    Ok(items) -> items
    Error(_) -> []
  }
}

/// Every session that holds at least one browser, so a client can show a way
/// to watch it only where there is something to watch, in one request.
pub fn sessions(registry: Registry) -> List(String) {
  let Registry(subject) = registry
  case actor_call.try_call(subject, 2000, fn(reply) { Sessions(reply) }) {
    Ok(items) -> items
    Error(_) -> []
  }
}

/// The CDP endpoint of one registered browser, for the relay.
pub fn endpoint(
  registry: Registry,
  session: String,
  id: String,
) -> Result(String, Nil) {
  let Registry(subject) = registry
  case
    actor_call.try_call(subject, 2000, fn(reply) { Lookup(session, id, reply) })
  {
    Ok(found) -> found
    Error(_) -> Error(Nil)
  }
}

/// Notes a person's input in a browser's view at `at`, monotonic ms, so the
/// kernel does not close a browser someone is driving.
pub fn touch(registry: Registry, session: String, id: String, at: Int) -> Nil {
  let Registry(subject) = registry
  process.send(subject, Touch(session, id, at))
  Nil
}

/// When a person last gave input in a browser's view, in monotonic ms, or
/// `Unavailable` when the registry does not answer, which is not "never".
pub fn last_input(
  registry: Registry,
  session: String,
  id: String,
) -> Result(Option(Int), Error) {
  let Registry(subject) = registry
  actor_call.try_call(subject, 2000, fn(reply) { LastInput(session, id, reply) })
  |> result.replace_error(Unavailable)
}

/// A refusal's code and sentence for the kernel's host call.
pub fn describe(error: Error) -> #(String, String) {
  case error {
    Full -> #(
      "limit",
      "at most 8 browsers per session; close one to watch another",
    )
    Unavailable -> #("unavailable", "the browser registry is unavailable")
  }
}

fn loop(state: State, subject: Subject(Message)) -> Nil {
  let message =
    process.new_selector()
    |> process.select(subject)
    |> process.selector_receive_forever
  loop(handle(state, message), subject)
}

fn handle(state: State, message: Message) -> State {
  case message {
    Register(session, record, reply) ->
      register_record(state, session, record, reply)
    Unregister(session, id) -> forget_record(state, session, id)
    Touch(session, id, at) ->
      case held(state, session, id) {
        True ->
          State(..state, inputs: dict.insert(state.inputs, #(session, id), at))
        False -> state
      }
    LastInput(session, id, reply) -> {
      process.send(
        reply,
        dict.get(state.inputs, #(session, id)) |> option.from_result,
      )
      state
    }
    Sessions(reply) -> {
      process.send(reply, dict.keys(state.by_session))
      state
    }
    Listing(session, reply) -> {
      let items =
        dict.get(state.by_session, session)
        |> result.unwrap([])
        |> list.map(fn(item) { Public(item.id, item.owned, item.registered_at) })
      process.send(reply, items)
      state
    }
    Lookup(session, id, reply) -> {
      let found =
        dict.get(state.by_session, session)
        |> result.unwrap([])
        |> list.find(fn(item) { item.id == id })
        |> result.map(fn(item) { item.endpoint })
      process.send(reply, found)
      state
    }
  }
}

fn register_record(
  state: State,
  session: String,
  record: Record,
  reply: Subject(Result(Nil, Error)),
) -> State {
  let held =
    dict.get(state.by_session, session)
    |> result.unwrap([])
    |> list.filter(fn(item) { item.id != record.id })
  case list.length(held) >= per_session_limit {
    True -> {
      process.send(reply, Error(Full))
      state
    }
    False -> {
      process.send(reply, Ok(Nil))
      State(
        ..state,
        by_session: dict.insert(state.by_session, session, [record, ..held]),
      )
    }
  }
}

fn forget_record(state: State, session: String, id: String) -> State {
  let kept =
    dict.get(state.by_session, session)
    |> result.unwrap([])
    |> list.filter(fn(item) { item.id != id })
  let inputs = dict.delete(state.inputs, #(session, id))
  // A session with nothing left is forgotten, so the table holds only
  // sessions with a browser rather than every session that ever had one.
  case kept {
    [] -> State(dict.delete(state.by_session, session), inputs)
    _ -> State(dict.insert(state.by_session, session, kept), inputs)
  }
}

fn held(state: State, session: String, id: String) -> Bool {
  dict.get(state.by_session, session)
  |> result.unwrap([])
  |> list.any(fn(item) { item.id == id })
}
