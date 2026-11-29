//// One MCP server connection: a process that owns its transport, numbers
//// albedo's requests, matches their responses, and answers what the server
//// asks. Over stdio the process owns the server's port, and over a unix
//// socket the socket it connected to, both speaking newline-delimited
//// frames; over streamable HTTP each message goes out as its own POST from a
//// linked worker (`mcp/http`), which reads the JSON or SSE response and
//// hands the messages back.
////
//// Opening follows the 2026-07-28 revision's backward-compatibility rules
//// (basic/versioning, basic/transports/stdio and streamable-http): a
//// `server/discover` probe first, the `initialize` handshake for a server
//// that does not answer it as a 2026-07-28 server would.

import albedo_clock
import albedo_ext_mcp/http
import albedo_ext_mcp/jsonrpc.{type Incoming, type Rejection}
import albedo_http/buffered
import albedo_http/route
import albedo_ports
import albedo_ports/subprocess
import albedo_ports/unix_socket
import albedo_process/actor_call
import albedo_sdk/network
import albedo_sdk/network_context
import gleam/bit_array
import gleam/bytes_tree.{type BytesTree}
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree.{type StringTree}

/// Revisions without a handshake, newest first: each request carries its
/// version and the client's capabilities in `_meta`.
const modern_versions = ["2026-07-28"]

/// Revisions opened with `initialize`, newest first; the first is offered.
const legacy = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

/// How long a stdio server may leave the `server/discover` probe unanswered
/// before `initialize` follows it. The probe stays open, so a slow 2026-07-28
/// server that answers it later is still recognised.
const probe_ms = 1000

/// Pages a list may take before the server's cursor is not believed.
const max_pages = 100

/// The Events extension's identifier (extension negotiation, 2026-07-28
/// basic/versioning). A server advertising it under `capabilities.extensions`
/// may be sent `events/*`; a client declares it per request to say it
/// understands them.
pub const events_extension = "io.modelcontextprotocol/events"

/// How long closing an HTTP session waits for its DELETE.
const delete_ms = 1500

/// Channel notifications a server may push before `on_channel` registers,
/// kept for the listener that follows. A server may push as soon as the
/// connection opens, which is a message hop before the listener registers; a
/// full backlog loses its oldest notification, so a slow listener loses the
/// oldest events first.
const channel_backlog = 32

/// Reconnections in a row that may hear nothing before the server's stream
/// is given up, and the longest wait between them.
const max_listen_failures = 8

const max_listen_wait_ms = 60_000

pub type Transport {
  /// A server run as `executable arguments` with exactly `environment`.
  Stdio(executable: String, arguments: List(String), environment: Environment)
  /// A server this process reaches at the unix socket `path` and owns: the
  /// same newline-delimited frames as a stdio server's port, with no program
  /// behind it.
  Socket(path: String)
  /// A streamable HTTP endpoint, the headers every request carries, and
  /// its OAuth sign-in when it may have one.
  Http(url: String, headers: List(#(String, String)), auth: Option(Auth))
}

/// An HTTP server's OAuth sign-in (MCP basic/authorization). `token(None)`
/// is the bearer token for the next request, None when the server has no
/// sign-in; `token(Some(refused))` replaces a token the server refused with
/// 401, refreshing it once. Error means the server needs the user to sign
/// in, and why. `challenged(status, www_authenticate)` records a 401 or 403
/// the token could not get past and returns that reason.
pub type Auth {
  Auth(
    token: fn(Option(String)) -> Result(Option(String), String),
    challenged: fn(Int, String) -> String,
  )
}

/// Why a client did not start.
pub type StartError {
  Unreachable(reason: String)
  /// The server wants an OAuth sign-in albedo does not have.
  NeedsSignIn(reason: String)
}

/// An Erlang port environment: names to values, or to `false` to unset.
pub type Environment =
  subprocess.PortEnvironment

pub type Failure {
  /// No answer within the request's timeout; the request was cancelled and
  /// its outcome is unknown.
  Timeout
  /// The server answered with a JSON-RPC error.
  Rejected(code: Int, message: String)
  /// The connection failed or closed before the answer came.
  Lost(reason: String)
  /// The answer did not have the shape the method promises.
  Invalid(reason: String)
  /// The server refused the request for want of a sign-in, or of a wider
  /// one, before running it.
  Unauthorized(reason: String)
}

pub opaque type Client {
  /// `opened` is the `server/discover` or `initialize` result; `modern` says
  /// which, because only a 2026-07-28 server negotiates extensions per
  /// request.
  Client(subject: Subject(Message), pid: Pid, opened: Dynamic, modern: Bool)
}

/// What one byte channel reported: the stdio server's port, or the socket a
/// socket server answers on.
type Channel {
  /// A frame's bytes, without the newline, and whether a newline ended it
  /// rather than the channel's buffer.
  Line(bytes: BitArray, complete: Bool)
  /// The stdio server's program exited with `status`.
  Exited(status: Int)
  /// The socket's peer closed it, or the connection failed.
  Closed
  Other
}

/// The bytes of a frame still arriving over a byte channel, and how many so
/// far, which the line cap is checked against.
type Frames {
  Frames(bytes: BytesTree, size: Int)
}

/// The protocol a server was found to speak.
type Era {
  /// A 2026-07-28 or later server: no session, `_meta` on every request.
  Modern(version: String)
  /// A server that `initialize` opened at this version.
  Legacy(version: String)
}

type Message {
  Call(
    method: String,
    params: String,
    headers: List(#(String, String)),
    extensions: List(String),
    timeout: Int,
    reply: Subject(Result(Dynamic, Failure)),
  )
  Expired(id: Int)
  Watch(changed: fn() -> Nil)
  /// The server said its event types changed, or which they are.
  WatchEvents(changed: fn() -> Nil)
  /// Hand each channel notification the server pushes to `notify`.
  WatchChannel(notify: fn(Dynamic) -> Nil)
  Transfer(owner: Pid, reply: Subject(Result(Nil, Nil)))
  OwnerDown
  Close
  FromChannel(Channel)
  /// The session id an HTTP response assigned.
  Session(id: String)
  Received(messages: List(Incoming))
  /// A worker finished its POST; `id` is the request it carried, if any.
  Posted(worker: Pid, id: Option(Int), outcome: http.Outcome)
  /// A worker's POST was refused for want of a sign-in.
  Denied(worker: Pid, id: Option(Int), reason: String)
  /// The server's own stream ended.
  Listened(end: http.StreamEnd)
  Relisten
}

type Waiter {
  Caller(reply: Subject(Result(Dynamic, Failure)))
  /// `server/discover` or `initialize`, sent while opening.
  Opener
}

type Pending {
  Pending(waiter: Waiter, timer: process.Timer)
}

type Link {
  /// A stdio server's port, which the client owns.
  Pipe(port: Port)
  /// A server's connected unix socket, which the client owns.
  Wire(socket: unix_socket.Socket)
  Web(
    url: String,
    headers: List(#(String, String)),
    auth: Option(Auth),
    session: Option(String),
    workers: Dict(Int, Pid),
  )
}

/// Where opening the connection is.
type Opening {
  Opening(
    started: Subject(Result(#(Subject(Message), Dynamic, Bool), StartError)),
    /// The `server/discover` probe, while it waits.
    probe: Option(Int),
    handshake: Handshake,
    /// Over HTTP, the result `initialize` returned while
    /// `notifications/initialized` waits to be accepted, so no request can
    /// overtake it.
    announcing: Option(Dynamic),
  )
}

/// Where the `initialize` request is.
type Handshake {
  Unsent
  Sent(id: Int)
  /// The server refused it while the stdio probe was still open.
  Declined(reason: String)
}

/// The stream an HTTP server sends its own messages on.
type Listener {
  Silent
  Listening(worker: Pid, failures: Int)
  Waiting(failures: Int)
}

type State {
  State(
    subject: Subject(Message),
    link: Link,
    /// The frame the channel is still delivering.
    frames: Frames,
    startup_ms: Int,
    next_id: Int,
    pending: Dict(Int, Pending),
    opening: Option(Opening),
    era: Option(Era),
    capabilities: Dynamic,
    /// Called when the server says a list changed.
    changed: Option(fn() -> Nil),
    /// Called when the server says its event types changed.
    events_changed: Option(fn() -> Nil),
    /// Called with each channel notification's params.
    channel: Option(fn(Dynamic) -> Nil),
    /// Channel notifications pushed before `on_channel` registered, oldest
    /// first, never more than `channel_backlog` of them.
    channel_backlog: List(Dynamic),
    listener: Listener,
    /// The last event the server's stream delivered, "" before any.
    last_event: String,
    owner_monitors: List(process.Monitor),
    /// POST workers carrying no request id; they end in `shut` too.
    anonymous_workers: List(Pid),
  )
}

/// Connects and opens the connection within `startup_ms`. The client process
/// is not linked to the caller; `close` ends it. The client monitors `owner`
/// before it opens a port or starts an HTTP worker and shuts down, closing
/// its transport and failing pending callers, when `owner` exits for any
/// reason. If `owner` is already dead, nothing is opened.
pub fn start(
  transport: Transport,
  startup_ms: Int,
  owner: Pid,
) -> Result(Client, StartError) {
  start_with_owners(transport, startup_ms, [owner])
}

/// Cold preparation watches both owners until transfer to an owned connector.
pub fn start_owned(
  transport: Transport,
  startup_ms: Int,
  preparer: Pid,
  runtime: Pid,
) -> Result(Client, StartError) {
  start_with_owners(transport, startup_ms, list.unique([preparer, runtime]))
}

fn start_with_owners(
  transport: Transport,
  startup_ms: Int,
  owners: List(Pid),
) -> Result(Client, StartError) {
  use route <- result.try(case transport {
    Stdio(..) | Socket(..) -> Ok(route.Direct)
    Http(..) -> network.resolve(network.Mcp) |> result.map_error(Unreachable)
  })
  let started = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      use <- network_context.with_route(route)
      run(transport, startup_ms, started, owners)
    })
  let monitor = process.monitor(pid)
  let outcome =
    process.new_selector()
    |> process.select(started)
    |> process.select_specific_monitor(monitor, fn(_) {
      Error(Unreachable("the MCP client exited"))
    })
    |> process.selector_receive(albedo_clock.delay_ms(startup_ms) + 250)
  case outcome {
    Ok(Ok(#(subject, opened, modern))) -> {
      process.demonitor_process(monitor)
      Ok(Client(subject, pid, opened, modern))
    }
    Ok(Error(reason)) -> {
      stop(pid, monitor, started)
      Error(reason)
    }
    Error(Nil) -> {
      stop(pid, monitor, started)
      Error(Unreachable("the MCP server did not initialize in time"))
    }
  }
}

/// Kills a client that failed to start, and drops a ready message it sent
/// first, so nothing stray stays in the caller's mailbox.
fn stop(
  pid: Pid,
  monitor: process.Monitor,
  started: Subject(Result(#(Subject(Message), Dynamic, Bool), StartError)),
) -> Nil {
  process.kill(pid)
  let _ =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(1000)
  process.demonitor_process(monitor)
  let _ = process.receive(started, 0)
  Nil
}

/// Acknowledged owner change: the client monitors `owner` first, then
/// drops the previous owner. Error when the client is gone or the new
/// owner is already dead. A failed call may have transferred ownership before
/// its reply was lost, so callers must dispose of the client on Error.
pub fn transfer(client: Client, owner: Pid) -> Result(Nil, Nil) {
  actor_call.try_call(client.subject, 5000, fn(reply) { Transfer(owner, reply) })
  |> result.unwrap(Error(Nil))
}

/// The client's process, for monitoring.
pub fn pid(client: Client) -> Pid {
  client.pid
}

/// The capabilities the server declared in `server/discover` or
/// `initialize`.
pub fn capabilities(client: Client) -> Dynamic {
  declared(client.opened)
}

/// Whether the server speaks a 2026-07-28 revision. Only such a server
/// negotiates extensions per request, so only it can be asked for them.
pub fn modern(client: Client) -> Bool {
  client.modern
}

/// The settings object a modern server declared for extension `identifier`
/// (2026-07-28 basic/versioning, "Extension Negotiation"), or None when it
/// did not advertise one. A server that speaks an older revision advertises
/// no extensions, even if a stray `extensions` field is present.
pub fn extension(client: Client, identifier: String) -> Option(Dynamic) {
  case client.modern {
    False -> None
    True ->
      decode.run(
        client.opened,
        decode.at(["capabilities", "extensions", identifier], decode.dynamic),
      )
      |> option.from_result
  }
}

/// Whether the server declared the Claude Code channel capability
/// (`capabilities.experimental["claude/channel"]`) when it opened. Only its
/// presence matters: the contract leaves its value an empty object. The
/// experimental object is not revision-scoped, so a server opened with the
/// legacy `initialize` handshake declares it too, and `modern` is not asked.
pub fn channel(client: Client) -> Bool {
  declares_channel(declared(client.opened))
}

/// Whether a `capabilities` object declares the channel capability.
fn declares_channel(capabilities: Dynamic) -> Bool {
  decode.run(
    capabilities,
    decode.at(["experimental", "claude/channel"], decode.dynamic),
  )
  |> result.is_ok
}

/// Has the client hand `params` to `notify` each time the server pushes
/// `notifications/claude/channel`: first what the server pushed before this
/// registration (oldest first, at most `channel_backlog` of them), then each
/// later one. `params` is the notification's raw params value, JSON null when
/// it carried none, so the consumer decodes and bounds untrusted server data.
/// Registering again replaces the callback; a server that declared no channel
/// capability has its pushes dropped, never held.
pub fn on_channel(client: Client, notify: fn(Dynamic) -> Nil) -> Nil {
  process.send(client.subject, WatchChannel(notify))
}

fn declared(opened: Dynamic) -> Dynamic {
  decode.run(opened, decode.at(["capabilities"], decode.dynamic))
  |> result.unwrap(dynamic.properties([]))
}

/// What the server says about itself when it opens: its `instructions`, else
/// its `serverInfo` description or title, else "". Untrusted and unbounded.
pub fn description(client: Client) -> String {
  [["instructions"], ["serverInfo", "description"], ["serverInfo", "title"]]
  |> list.find_map(fn(path) {
    case decode.run(client.opened, decode.at(path, decode.string)) {
      Ok(text) if text != "" -> Ok(text)
      _ -> Error(Nil)
    }
  })
  |> result.unwrap("")
}

/// Has the client call `changed` whenever the server says its tools,
/// resources, or prompts changed.
pub fn on_change(client: Client, changed: fn() -> Nil) -> Nil {
  process.send(client.subject, Watch(changed))
}

/// Calls `changed` for the next event-type list change, then disarms it.
/// Register again before refreshing the list to retain a change during refresh
/// without letting an idle consumer's mailbox grow with every notification.
pub fn on_events_change(client: Client, changed: fn() -> Nil) -> Nil {
  process.send(client.subject, WatchEvents(changed))
}

/// Sends one request with `params` (a JSON object's text) and waits for its
/// result up to `timeout` ms, after which the server is told it is cancelled.
pub fn request(
  client: Client,
  method: String,
  params: String,
  timeout: Int,
) -> Result(Dynamic, Failure) {
  request_with(client, method, params, [], timeout)
}

/// `request`, mirroring `parameters` (header name, value) into HTTP headers
/// for a 2026-07-28 server, as a tool's `x-mcp-header` asks.
pub fn request_with(
  client: Client,
  method: String,
  params: String,
  parameters: List(#(String, String)),
  timeout: Int,
) -> Result(Dynamic, Failure) {
  send_call(client, method, params, parameters, [], timeout)
}

/// `request_with` for a request that declares the client understands
/// extension `identifiers`: each goes in the per-request
/// `clientCapabilities.extensions` object with empty settings, as the
/// extension negotiation asks. A server that speaks an older revision
/// ignores the declaration; the caller decides whether that is usable.
pub fn request_with_extensions(
  client: Client,
  method: String,
  params: String,
  parameters: List(#(String, String)),
  extensions: List(String),
  timeout: Int,
) -> Result(Dynamic, Failure) {
  send_call(client, method, params, parameters, extensions, timeout)
}

fn send_call(
  client: Client,
  method: String,
  params: String,
  parameters: List(#(String, String)),
  extensions: List(String),
  timeout: Int,
) -> Result(Dynamic, Failure) {
  let wait = albedo_clock.delay_ms(timeout) + 1000
  case
    actor_call.try_call(client.subject, wait, fn(reply) {
      Call(method, params, parameters, extensions, timeout, reply)
    })
  {
    Ok(outcome) -> outcome
    Error(actor_call.TimedOut) -> Error(Timeout)
    Error(actor_call.CalleeDown) -> Error(Lost("the MCP connection closed"))
  }
}

/// Every item of a paginated list such as `tools/list`, following
/// `nextCursor`; `key` names the items in each page. Each page has `timeout`.
pub fn list(
  client: Client,
  method: String,
  key: String,
  timeout: Int,
) -> Result(List(Dynamic), Failure) {
  pages(client, method, key, timeout, None, [], max_pages)
}

fn pages(
  client: Client,
  method: String,
  key: String,
  timeout: Int,
  cursor: Option(String),
  collected: List(List(Dynamic)),
  left: Int,
) -> Result(List(Dynamic), Failure) {
  let params = case cursor {
    None -> "{}"
    Some(cursor) ->
      json.to_string(json.object([#("cursor", json.string(cursor))]))
  }
  use page <- result.try(request(client, method, params, timeout))
  let decoder = {
    use items <- decode.field(key, decode.list(decode.dynamic))
    use next <- decode.optional_field(
      "nextCursor",
      None,
      decode.optional(decode.string),
    )
    decode.success(#(items, next))
  }
  case decode.run(page, decoder) {
    Error(_) -> Error(Invalid(method <> " returned no " <> key))
    Ok(#(items, None)) -> Ok(list.flatten(list.reverse([items, ..collected])))
    Ok(#(_, Some(_))) if left <= 1 ->
      Error(Invalid(method <> " paginated past " <> int.to_string(max_pages)))
    Ok(#(items, next)) ->
      pages(client, method, key, timeout, next, [items, ..collected], left - 1)
  }
}

/// Asks the client to close its transport and end. Callers that need it gone
/// monitor its pid.
pub fn close(client: Client) -> Nil {
  process.send(client.subject, Close)
}

fn run(
  transport: Transport,
  startup_ms: Int,
  started: Subject(Result(#(Subject(Message), Dynamic, Bool), StartError)),
  owners: List(Pid),
) -> Nil {
  let owner_monitors = list.map(owners, process.monitor)
  case list.all(owners, process.is_alive) {
    False ->
      process.send(started, Error(Unreachable("the MCP client owner exited")))
    True -> {
      let subject = process.new_subject()
      let link = case transport {
        Stdio(executable, arguments, environment) ->
          open(executable, arguments, environment) |> result.map(Pipe)
        Socket(path) -> connect(path, startup_ms) |> result.map(Wire)
        Http(url, headers, auth) ->
          Ok(Web(url, headers, auth, None, dict.new()))
      }
      case link {
        Error(reason) -> process.send(started, Error(Unreachable(reason)))
        Ok(link) -> {
          let state =
            State(
              subject:,
              link:,
              frames: Frames(bytes_tree.new(), 0),
              startup_ms:,
              next_id: 0,
              pending: dict.new(),
              opening: Some(Opening(started, None, Unsent, None)),
              era: None,
              capabilities: dynamic.properties([]),
              changed: None,
              events_changed: None,
              channel: None,
              channel_backlog: [],
              listener: Silent,
              last_event: "",
              owner_monitors: owner_monitors,
              anonymous_workers: [],
            )
          case probe(state) {
            Ok(state) -> loop(state)
            Error(_) ->
              process.send(
                started,
                Error(Unreachable("the MCP server could not be reached")),
              )
          }
        }
      }
    }
  }
}

/// Sends `server/discover` as the newest modern revision. A stdio server
/// that stays silent gets `initialize` after `probe_ms`; over HTTP every
/// server answers, so the probe waits for it.
fn probe(state: State) -> Result(State, String) {
  let assert [newest, ..] = modern_versions
  let wait = case state.link {
    Pipe(_) | Wire(_) -> int.min(probe_ms, state.startup_ms)
    Web(..) -> state.startup_ms
  }
  let id = state.next_id
  use state <- result.map(send_request(
    state,
    Opener,
    "server/discover",
    "{}",
    [],
    [],
    wait,
    Some(Modern(newest)),
  ))
  update_opening(state, fn(opening) { Opening(..opening, probe: Some(id)) })
}

fn update_opening(state: State, change: fn(Opening) -> Opening) -> State {
  State(..state, opening: option.map(state.opening, change))
}

fn loop(state: State) -> Nil {
  let selector =
    list.fold(
      state.owner_monitors,
      process.new_selector() |> process.select(state.subject),
      fn(selector, monitor) {
        process.select_specific_monitor(selector, monitor, fn(_) { OwnerDown })
      },
    )
  let selector = case state.link {
    Pipe(port) ->
      selector
      |> albedo_ports.select(port, fn(event) { FromChannel(classify(event)) })
      |> process.select_other(fn(_) { FromChannel(Other) })
    Wire(socket) ->
      unix_socket.select(selector, socket, fn(event) {
        FromChannel(classify_socket(event))
      })
    Web(..) -> selector
  }
  case process.selector_receive_forever(selector) {
    OwnerDown -> shut(state, Unreachable("the MCP client owner exited"))
    Denied(worker, id, reason) ->
      case denied(retire_post(state, worker, id), id, reason) {
        Ok(state) -> loop(state)
        Error(Nil) -> shut(state, NeedsSignIn(reason))
      }
    message ->
      case handle(state, message) {
        Ok(state) -> loop(state)
        Error(reason) -> shut(state, Unreachable(reason))
      }
  }
}

fn transfer_owner(
  state: State,
  new_owner: Pid,
  reply: Subject(Result(Nil, Nil)),
) -> Result(State, String) {
  // Monitored before the liveness check, so an owner that dies right after
  // is still seen; the previous owner is dropped only once the new one holds.
  let new_monitor = process.monitor(new_owner)
  case process.is_alive(new_owner) {
    False -> {
      process.demonitor_process(new_monitor)
      process.send(reply, Error(Nil))
      Ok(state)
    }
    True -> {
      list.each(state.owner_monitors, process.demonitor_process)
      process.send(reply, Ok(Nil))
      Ok(State(..state, owner_monitors: [new_monitor]))
    }
  }
}

/// Retire each POST by its worker identity, including replies without an id.
fn retire_post(state: State, worker: Pid, id: Option(Int)) -> State {
  case id, state.link {
    Some(id), Web(workers:, ..) as web ->
      State(..state, link: Web(..web, workers: dict.delete(workers, id)))
    None, _ ->
      State(
        ..state,
        anonymous_workers: list.filter(state.anonymous_workers, fn(active) {
          active != worker
        }),
      )
    _, _ -> state
  }
}

/// A request refused for want of a sign-in fails as unauthorized; while the
/// connection is opening, the connection cannot open (Error).
fn denied(state: State, id: Option(Int), reason: String) -> Result(State, Nil) {
  case state.opening, id {
    Some(_), _ -> Error(Nil)
    None, Some(id) ->
      case dict.get(state.pending, id) {
        Ok(Pending(Caller(reply), _)) -> {
          process.send(reply, Error(Unauthorized(reason)))
          Ok(forget(state, id))
        }
        _ -> Ok(state)
      }
    None, None -> Ok(state)
  }
}

/// Handles one message; an Error ends the connection for that reason.
fn handle(state: State, message: Message) -> Result(State, String) {
  case message {
    Call(method, params, headers, extensions, timeout, reply) ->
      send_request(
        state,
        Caller(reply),
        method,
        params,
        headers,
        extensions,
        timeout,
        state.era,
      )
    Expired(id) -> expire(state, id)
    Watch(changed) -> Ok(State(..state, changed: Some(changed)))
    WatchEvents(changed) -> Ok(State(..state, events_changed: Some(changed)))
    WatchChannel(notify) -> {
      list.each(state.channel_backlog, notify)
      Ok(State(..state, channel: Some(notify), channel_backlog: []))
    }
    Transfer(new_owner, reply) -> transfer_owner(state, new_owner, reply)
    OwnerDown -> Error("the MCP client owner exited")
    Close -> Error("the MCP connection closed")
    FromChannel(Line(bytes, complete)) -> line(state, bytes, complete)
    FromChannel(Exited(status)) ->
      Error("the MCP server exited with status " <> int.to_string(status))
    FromChannel(Closed) -> Error("the MCP server closed the connection")
    FromChannel(Other) -> Ok(state)
    Session(id) ->
      case state.link, state.era, state.opening {
        // Only `initialize` may assign a session, and a 2026-07-28 server
        // has none.
        Web(..) as web, Some(Legacy(_)), _
        | Web(..) as web, None, Some(Opening(handshake: Sent(_), ..))
        -> Ok(State(..state, link: Web(..web, session: Some(id))))
        _, _, _ -> Ok(state)
      }
    Received(messages) -> list.try_fold(messages, state, receive)
    Posted(worker, id, outcome) ->
      posted(retire_post(state, worker, id), id, outcome)
    // `loop` answers these itself, since one can end the connection.
    Denied(..) -> Ok(state)
    Listened(end) -> listened(state, end)
    Relisten ->
      case state.listener {
        Waiting(failures) -> Ok(listen(state, failures))
        _ -> Ok(state)
      }
  }
}

/// Sends one request framed for `era`: none for `initialize`.
fn send_request(
  state: State,
  waiter: Waiter,
  method: String,
  params: String,
  parameters: List(#(String, String)),
  extensions: List(String),
  timeout: Int,
  era: Option(Era),
) -> Result(State, String) {
  let id = state.next_id
  let timer = albedo_clock.send_after(state.subject, timeout, Expired(id))
  let state =
    State(
      ..state,
      next_id: id + 1,
      pending: dict.insert(state.pending, id, Pending(waiter, timer)),
    )
  let #(params, headers) = framed(era, method, params, parameters, extensions)
  send(state, Some(id), jsonrpc.request(id, method, params), headers, timeout)
}

/// A request's params and the HTTP headers its revision asks for.
fn framed(
  era: Option(Era),
  method: String,
  params: String,
  parameters: List(#(String, String)),
  extensions: List(String),
) -> #(String, List(#(String, String))) {
  case era {
    None -> #(params, [])
    Some(Legacy(_)) -> #(params, [])
    Some(Modern(version)) -> {
      let headers = [
        #("mcp-protocol-version", version),
        #("mcp-method", method),
        ..list.map(parameters, fn(header) {
          #(header.0, header_value(header.1))
        })
      ]
      let headers = case named(method, params) {
        Some(name) -> [#("mcp-name", header_value(name)), ..headers]
        None -> headers
      }
      #(jsonrpc.with_meta(params, meta(version, extensions)), headers)
    }
  }
}

/// The per-request `_meta` of the 2026-07-28 revision (basic/index, "_meta").
/// Each extension in `extensions` is declared with empty settings, which says
/// the client understands it.
fn meta(version: String, extensions: List(String)) -> json.Json {
  let capabilities = case extensions {
    [] -> json.object([])
    _ ->
      json.object([
        #(
          "extensions",
          json.object(
            list.map(extensions, fn(identifier) {
              #(identifier, json.object([]))
            }),
          ),
        ),
      ])
  }
  json.object([
    #("io.modelcontextprotocol/protocolVersion", json.string(version)),
    #(
      "io.modelcontextprotocol/clientInfo",
      json.object([
        #("name", json.string("albedo")),
        #("version", json.string("1")),
      ]),
    ),
    #("io.modelcontextprotocol/clientCapabilities", capabilities),
  ])
}

/// What `Mcp-Name` carries: the tool, prompt, or event type name, or the
/// resource URI. `events/poll` names the event type it subscribes to.
fn named(method: String, params: String) -> Option(String) {
  let key = case method {
    "tools/call" | "prompts/get" | "events/poll" -> Ok("name")
    "resources/read" -> Ok("uri")
    _ -> Error(Nil)
  }
  case key {
    Error(Nil) -> None
    Ok(key) ->
      json.parse(params, decode.at([key], decode.string)) |> option.from_result
  }
}

/// A header value as the 2026-07-28 Streamable HTTP "Value Encoding" asks:
/// as is when it is plain visible ASCII, else base64 between the sentinels.
fn header_value(value: String) -> String {
  let plain =
    list.all(string.to_utf_codepoints(value), fn(point) {
      let code = string.utf_codepoint_to_int(point)
      code >= 0x20 && code <= 0x7E
    })
    && string.trim(value) == value
    && !{
      string.starts_with(value, "=?base64?") && string.ends_with(value, "?=")
    }
  case plain {
    True -> value
    False ->
      "=?base64?" <> bit_array.base64_encode(<<value:utf8>>, True) <> "?="
  }
}

/// Sends one frame. Over HTTP a worker posts it; `id` is the request it
/// carries, whose response the worker waits for.
fn send(
  state: State,
  id: Option(Int),
  frame: StringTree,
  headers: List(#(String, String)),
  timeout: Int,
) -> Result(State, String) {
  case state.link {
    Pipe(port) -> sent(albedo_ports.send(port, frame_line(frame)), state)
    Wire(socket) -> sent(unix_socket.send(socket, frame_line(frame)), state)
    Web(url, base, auth, session, workers) as web -> {
      let owner = state.subject
      let headers = post_headers(base, session, state.era, headers)
      let resumable = case state.era {
        Some(Legacy(_)) -> True
        _ -> False
      }
      let in_session = session != None
      let sink = sink(owner)
      let worker =
        spawn_routed(fn() {
          let posted =
            authorized(auth, headers, fn(headers) {
              http.post(
                url,
                headers,
                frame,
                id,
                in_session,
                resumable,
                timeout,
                sink,
              )
            })
          process.send(owner, case posted {
            Ok(outcome) -> Posted(process.self(), id, outcome)
            Error(reason) -> Denied(process.self(), id, reason)
          })
        })
      case id {
        Some(id) ->
          Ok(
            State(
              ..state,
              link: Web(..web, workers: dict.insert(workers, id, worker)),
            ),
          )
        None ->
          Ok(
            State(..state, anonymous_workers: [
              worker,
              ..state.anonymous_workers
            ]),
          )
      }
    }
  }
}

/// Runs `post` with the sign-in's bearer token. A 401 refreshes the token
/// once and posts again (2026-07-28 basic/authorization, "Token
/// Handling"); a challenge that remains, or a 403 for a wider scope, is the
/// sign-in's to record (Error). The server refused before running anything,
/// so posting again is safe. Without a sign-in a challenge is a refusal.
fn authorized(
  auth: Option(Auth),
  headers: List(#(String, String)),
  post: fn(List(#(String, String))) -> http.Outcome,
) -> Result(http.Outcome, String) {
  case auth {
    None ->
      case post(headers) {
        http.Challenged(status, _) -> Ok(http.Refused(status))
        outcome -> Ok(outcome)
      }
    Some(auth) -> {
      use token <- result.try(auth.token(None))
      case post(bearer(headers, token)), token {
        http.Challenged(401, _), Some(refused) -> {
          use fresh <- result.try(auth.token(Some(refused)))
          case post(bearer(headers, fresh)) {
            http.Challenged(status, challenge) ->
              Error(auth.challenged(status, challenge))
            outcome -> Ok(outcome)
          }
        }
        http.Challenged(status, challenge), _ ->
          Error(auth.challenged(status, challenge))
        outcome, _ -> Ok(outcome)
      }
    }
  }
}

fn bearer(
  headers: List(#(String, String)),
  token: Option(String),
) -> List(#(String, String)) {
  case token {
    Some(token) -> [#("authorization", "Bearer " <> token), ..headers]
    None -> headers
  }
}

/// The bearer token a request without a refusal to answer may carry.
fn current_token(auth: Option(Auth)) -> Option(String) {
  option.then(auth, fn(auth) {
    auth.token(None) |> option.from_result |> option.flatten
  })
}

fn sink(owner: Subject(Message)) -> http.Sink {
  http.Sink(
    received: fn(messages) { process.send(owner, Received(messages)) },
    session: fn(id) { process.send(owner, Session(id)) },
  )
}

fn notify(
  state: State,
  method: String,
  params: json.Json,
) -> Result(State, String) {
  send(state, None, jsonrpc.notification(method, params), [], 10_000)
}

fn expire(state: State, id: Int) -> Result(State, String) {
  case dict.get(state.pending, id), state.opening {
    Error(Nil), _ -> Ok(state)
    // A stdio server left the probe unanswered: try `initialize` too.
    Ok(Pending(Opener, _)),
      Some(Opening(probe: Some(probe), handshake: Unsent, ..))
      if probe == id
    -> handshake(state)
    Ok(Pending(Opener, _)), _ ->
      Error("the MCP server did not initialize in time")
    Ok(Pending(Caller(reply), _)), _ -> {
      process.send(reply, Error(Timeout))
      let state = abandon(forget(state, id), id)
      case state.era, state.link {
        // Closing its stream was the cancellation (2026-07-28
        // streamable-http, "Cancellation").
        Some(Modern(_)), Web(..) -> Ok(state)
        _, _ ->
          notify(
            state,
            "notifications/cancelled",
            json.object([
              #("requestId", json.int(id)),
              #("reason", json.string("timed out")),
            ]),
          )
      }
    }
  }
}

/// Drops a request that has its answer and stops its timer. Its HTTP worker
/// ends by itself once it has read the answer.
fn forget(state: State, id: Int) -> State {
  case dict.get(state.pending, id) {
    Ok(Pending(_, timer)) -> {
      process.cancel_timer(timer)
      Nil
    }
    Error(Nil) -> Nil
  }
  State(..state, pending: dict.delete(state.pending, id))
}

/// Stops the HTTP worker still waiting on a request that timed out.
fn abandon(state: State, id: Int) -> State {
  case state.link {
    Web(workers:, ..) as web ->
      case dict.get(workers, id) {
        Ok(worker) -> {
          process.unlink(worker)
          process.kill(worker)
          State(..state, link: Web(..web, workers: dict.delete(workers, id)))
        }
        Error(Nil) -> state
      }
    Pipe(_) -> state
    Wire(_) -> state
  }
}

/// Adds one channel message's bytes to the frame arriving, and decodes the
/// frame once its newline ends it.
fn line(
  state: State,
  bytes: BitArray,
  complete: Bool,
) -> Result(State, String) {
  let Frames(partial, size) = state.frames
  let size = size + bit_array.byte_size(bytes)
  use <- guard(
    size > http.max_message_bytes,
    "the MCP server sent a line too long",
  )
  let partial = bytes_tree.append(partial, bytes)
  case complete {
    False -> Ok(State(..state, frames: Frames(partial, size)))
    True -> {
      let state = State(..state, frames: Frames(bytes_tree.new(), 0))
      case bit_array.to_string(bytes_tree.to_bit_array(partial)) {
        Ok("") -> Ok(state)
        Ok(text) ->
          case jsonrpc.decode(text) {
            Ok(messages) -> list.try_fold(messages, state, receive)
            Error(Nil) -> Ok(state)
          }
        Error(Nil) -> Ok(state)
      }
    }
  }
}

fn guard(
  when: Bool,
  reason: String,
  next: fn() -> Result(a, String),
) -> Result(a, String) {
  case when {
    True -> Error(reason)
    False -> next()
  }
}

fn receive(state: State, message: Incoming) -> Result(State, String) {
  case message {
    jsonrpc.Response(id, outcome) ->
      case dict.get(state.pending, id) {
        Error(Nil) -> Ok(state)
        Ok(Pending(Caller(reply), _)) -> {
          process.send(reply, completed(outcome))
          Ok(forget(state, id))
        }
        Ok(Pending(Opener, _)) -> opened(forget(state, id), id, outcome)
      }
    jsonrpc.Request(id, "ping") ->
      send(state, None, jsonrpc.result(id, json.object([])), [], 10_000)
    jsonrpc.Request(id, method) ->
      send(
        state,
        None,
        jsonrpc.error(
          id,
          jsonrpc.method_not_found,
          "Method not found: " <> method,
        ),
        [],
        10_000,
      )
    jsonrpc.Notification("notifications/tools/list_changed", _)
    | jsonrpc.Notification("notifications/resources/list_changed", _)
    | jsonrpc.Notification("notifications/prompts/list_changed", _) -> {
      case state.changed {
        Some(changed) -> changed()
        None -> Nil
      }
      Ok(state)
    }
    jsonrpc.Notification("notifications/events/list_changed", _) -> {
      case state.events_changed {
        Some(changed) -> {
          changed()
          Ok(State(..state, events_changed: None))
        }
        None -> Ok(state)
      }
    }
    // The Claude Code channel contract: a server pushes one message per
    // notification. Its params are untrusted server data, handed over raw so
    // the consumer decodes and bounds them.
    jsonrpc.Notification("notifications/claude/channel", params) ->
      Ok(channel_notification(state, params))
    jsonrpc.Notification(_, _) -> Ok(state)
  }
}

/// Hands a channel notification to the listener, or holds it for the one that
/// registers next: a server pushing as the connection opens sends one before
/// the listener's registration reaches the client, and every reconnect begins
/// with that gap again. A server that declared no channel capability has no
/// listener to wait for, so its stray notification is dropped, not held.
fn channel_notification(state: State, params: Dynamic) -> State {
  case state.channel {
    Some(notify) -> {
      notify(params)
      state
    }
    None ->
      case declares_channel(state.capabilities) {
        True -> hold_channel(state, params)
        False -> state
      }
  }
}

/// Holds one notification for the listener, oldest first, dropping the oldest
/// once the backlog is full.
fn hold_channel(state: State, params: Dynamic) -> State {
  let held = list.append(state.channel_backlog, [params])
  let count = list.length(held)
  State(..state, channel_backlog: case count > channel_backlog {
    True -> list.drop(held, count - channel_backlog)
    False -> held
  })
}

/// A request's answer. Albedo declares only the extensions it understands and
/// no interactive capability, so a server asking for input (2026-07-28
/// basic/patterns/mrtr) cannot be served.
fn completed(outcome: Result(Dynamic, Rejection)) -> Result(Dynamic, Failure) {
  case outcome {
    Error(rejection) -> Error(Rejected(rejection.code, rejection.message))
    Ok(value) ->
      case decode.run(value, decode.at(["resultType"], decode.string)) {
        Ok("input_required") ->
          Error(Invalid("the MCP server asked for input albedo cannot give"))
        _ -> Ok(value)
      }
  }
}

/// The answer to `server/discover` or `initialize`.
fn opened(
  state: State,
  id: Int,
  outcome: Result(Dynamic, Rejection),
) -> Result(State, String) {
  case state.opening {
    Some(Opening(probe: Some(probe), ..)) if probe == id -> {
      let state =
        update_opening(state, fn(opening) { Opening(..opening, probe: None) })
      discovered(state, outcome)
    }
    Some(Opening(handshake: Sent(handshake), ..)) if handshake == id ->
      initialized(state, outcome)
    _ -> Ok(state)
  }
}

/// Reads the probe's answer: a DiscoverResult or an
/// UnsupportedProtocolVersionError names the versions a modern server
/// speaks; any other error means a server that needs `initialize`
/// (2026-07-28 basic/versioning, "Backward Compatibility"). Albedo speaks
/// one modern version, the one it probed with, so a modern server that
/// refuses it can only be opened with `initialize`.
fn discovered(
  state: State,
  outcome: Result(Dynamic, Rejection),
) -> Result(State, String) {
  let versions = case outcome {
    Ok(value) -> {
      let decoder = {
        use versions <- decode.field(
          "supportedVersions",
          decode.list(decode.string),
        )
        decode.success(#(versions, value))
      }
      decode.run(value, decoder) |> option.from_result
    }
    Error(jsonrpc.Rejection(code:, data:, ..))
      if code == jsonrpc.unsupported_protocol_version
    ->
      decode.run(data, decode.at(["supported"], decode.list(decode.string)))
      |> result.map(fn(versions) { #(versions, dynamic.properties([])) })
      |> option.from_result
    Error(_) -> None
  }
  case versions, outcome {
    Some(#(versions, opened)), Ok(_) ->
      case first_shared(modern_versions, versions) {
        Ok(version) -> ready(state, Modern(version), opened)
        Error(Nil) -> handshake_for(state, versions)
      }
    // A modern server that does not speak albedo's modern version.
    Some(#(versions, _)), Error(_) -> handshake_for(state, versions)
    None, Error(jsonrpc.Rejection(code:, message:, ..))
      if code == jsonrpc.header_mismatch
      || code == jsonrpc.missing_client_capability
    -> Error("the MCP server refused server/discover: " <> message)
    None, _ -> handshake(state)
  }
}

fn first_shared(
  ours: List(String),
  theirs: List(String),
) -> Result(String, Nil) {
  list.find(ours, list.contains(theirs, _))
}

/// Falls back to `initialize` when the versions a modern server named
/// include one albedo opens that way.
fn handshake_for(
  state: State,
  versions: List(String),
) -> Result(State, String) {
  case first_shared(legacy, versions) {
    Ok(_) -> handshake(state)
    Error(Nil) ->
      Error(
        "the MCP server speaks no protocol albedo supports: "
        <> string.join(versions, ", "),
      )
  }
}

/// Sends `initialize`, unless it already went out.
fn handshake(state: State) -> Result(State, String) {
  case state.opening {
    Some(Opening(handshake: Declined(reason), ..)) -> Error(reason)
    Some(Opening(handshake: Unsent, ..)) -> {
      let assert [offered, ..] = legacy
      let params =
        json.object([
          #("protocolVersion", json.string(offered)),
          #("capabilities", json.object([])),
          #(
            "clientInfo",
            json.object([
              #("name", json.string("albedo")),
              #("version", json.string("1")),
            ]),
          ),
        ])
        |> json.to_string
      let id = state.next_id
      use state <- result.map(send_request(
        state,
        Opener,
        "initialize",
        params,
        [],
        [],
        state.startup_ms,
        None,
      ))
      update_opening(state, fn(opening) {
        Opening(..opening, handshake: Sent(id))
      })
    }
    _ -> Ok(state)
  }
}

fn initialized(
  state: State,
  outcome: Result(Dynamic, Rejection),
) -> Result(State, String) {
  let assert Some(opening) = state.opening
  let decoder = {
    use version <- decode.field("protocolVersion", decode.string)
    decode.success(version)
  }
  let accepted = case outcome {
    Error(rejection) ->
      Error("the MCP server refused to initialize: " <> rejection.message)
    Ok(value) ->
      case decode.run(value, decoder) {
        Error(_) ->
          Error("the MCP server answered initialize without a protocol version")
        Ok(version) ->
          case list.contains(legacy, version) {
            True -> Ok(#(version, value))
            False ->
              Error("the MCP server speaks unsupported protocol " <> version)
          }
      }
  }
  case accepted, opening.probe {
    // A stdio probe still open may yet be answered by a modern server.
    Error(reason), Some(_) ->
      Ok(
        update_opening(state, fn(opening) {
          Opening(..opening, handshake: Declined(reason))
        }),
      )
    Error(reason), None -> Error(reason)
    Ok(#(version, opened)), probe -> {
      let state = case probe {
        Some(probe) -> forget(state, probe)
        None -> state
      }
      let state =
        update_opening(state, fn(opening) {
          Opening(..opening, probe: None, handshake: Unsent)
        })
      case state.link {
        Web(..) -> {
          let state =
            State(..state, era: Some(Legacy(version)))
            |> update_opening(fn(opening) {
              Opening(..opening, announcing: Some(opened))
            })
          notify(state, "notifications/initialized", json.object([]))
        }
        Pipe(_) | Wire(_) -> {
          use state <- result.try(ready(state, Legacy(version), opened))
          notify(state, "notifications/initialized", json.object([]))
        }
      }
    }
  }
}

/// Reports the client started, drops the opening request still waiting, and
/// opens the server's own stream.
fn ready(state: State, era: Era, opened: Dynamic) -> Result(State, String) {
  let assert Some(opening) = state.opening
  let modern = case era {
    Modern(_) -> True
    Legacy(_) -> False
  }
  process.send(opening.started, Ok(#(state.subject, opened, modern)))
  let capabilities = declared(opened)
  let state = case opening.probe {
    Some(id) -> forget(state, id)
    None -> state
  }
  let state = case opening.handshake {
    Sent(id) -> forget(state, id)
    _ -> state
  }
  let state =
    State(..state, opening: None, era: Some(era), capabilities: capabilities)
  case era, state.link {
    Legacy(_), Pipe(_) -> Ok(state)
    Legacy(_), Wire(_) -> Ok(state)
    Modern(_), _ ->
      case changes(capabilities) {
        True -> subscribe(state)
        False -> Ok(state)
      }
    Legacy(_), Web(..) -> Ok(listen(state, 0))
  }
}

/// Whether the server says any of its lists can change, event types
/// included.
fn changes(capabilities: Dynamic) -> Bool {
  list.any(["tools", "resources", "prompts"], fn(kind) {
    decode.run(capabilities, decode.at([kind, "listChanged"], decode.bool))
    == Ok(True)
  })
  || events_changes(capabilities)
}

/// Whether the server declared that its event types can change
/// (`extensions["io.modelcontextprotocol/events"].listChanged`).
fn events_changes(capabilities: Dynamic) -> Bool {
  decode.run(
    capabilities,
    decode.at(["extensions", events_extension, "listChanged"], decode.bool),
  )
  == Ok(True)
}

/// Asks a modern server for its list changes with `subscriptions/listen`
/// (2026-07-28 basic/patterns/subscriptions). Over stdio the notifications
/// arrive on the one channel; over HTTP a worker holds the stream.
fn subscribe(state: State) -> Result(State, String) {
  case state.link {
    Web(..) -> Ok(listen(state, 0))
    Pipe(_) | Wire(_) -> {
      let id = state.next_id
      let state = State(..state, next_id: id + 1)
      let #(frame, _) = subscription(state, id)
      send(state, None, frame, [], 10_000)
    }
  }
}

fn subscription(
  state: State,
  id: Int,
) -> #(StringTree, List(#(String, String))) {
  let filters = [
    #("toolsListChanged", json.bool(True)),
    #("resourcesListChanged", json.bool(True)),
    #("promptsListChanged", json.bool(True)),
  ]
  let filters = case events_changes(state.capabilities) {
    True -> list.append(filters, [#("eventsListChanged", json.bool(True))])
    False -> filters
  }
  let params =
    json.object([#("notifications", json.object(filters))])
    |> json.to_string
  let extensions = case events_changes(state.capabilities) {
    True -> [events_extension]
    False -> []
  }
  let #(params, headers) =
    framed(state.era, "subscriptions/listen", params, [], extensions)
  #(jsonrpc.request(id, "subscriptions/listen", params), headers)
}

/// Opens the stream an HTTP server sends its own messages on: the GET
/// stream of a 2025-11-25 session (basic/transports, "Listening for Messages
/// from the Server") or a modern server's `subscriptions/listen`.
fn listen(state: State, failures: Int) -> State {
  let assert Web(url, base, auth, session, _) = state.link
  let #(how, headers, state) = case state.era {
    Some(Modern(_)) -> {
      let id = state.next_id
      let state = State(..state, next_id: id + 1)
      let #(frame, headers) = subscription(state, id)
      #(http.Subscribe(frame, id), headers, state)
    }
    _ -> #(http.Get(state.last_event), [], state)
  }
  let headers = post_headers(base, session, state.era, headers)
  let in_session = session != None
  let owner = state.subject
  let sink = sink(owner)
  let worker =
    spawn_routed(fn() {
      let headers = bearer(headers, current_token(auth))
      process.send(
        owner,
        Listened(http.listen(url, headers, how, in_session, sink)),
      )
    })
  State(..state, listener: Listening(worker, failures))
}

/// A linked worker on the client's route.
fn spawn_routed(run: fn() -> Nil) -> Pid {
  process.spawn(network_context.carried(run))
}

/// Reconnects a stream that dropped, after the wait the server asked for
/// and at least one that doubles with each attempt that heard nothing.
fn listened(state: State, end: http.StreamEnd) -> Result(State, String) {
  let failures = case state.listener {
    Listening(_, failures) -> failures
    _ -> 0
  }
  case end {
    http.Unsupported | http.Closed -> Ok(State(..state, listener: Silent))
    http.StreamSessionGone -> Error("the MCP server ended the session")
    http.Dropped(last_event, retry, heard) -> {
      let failures = case heard {
        True -> 0
        False -> failures + 1
      }
      let state = State(..state, last_event: last_event)
      case failures > max_listen_failures {
        True -> Ok(State(..state, listener: Silent))
        False -> {
          let backoff =
            int.min(
              1000 * int.bitwise_shift_left(1, failures),
              max_listen_wait_ms,
            )
          let wait =
            int.max(backoff, option.unwrap(retry, 0))
            |> int.min(max_listen_wait_ms)
          albedo_clock.send_after(state.subject, wait, Relisten)
          Ok(State(..state, listener: Waiting(failures)))
        }
      }
    }
  }
}

fn posted(
  state: State,
  id: Option(Int),
  outcome: http.Outcome,
) -> Result(State, String) {
  let probing = case state.opening, id {
    Some(Opening(probe: Some(probe), ..)), Some(id) ->
      probe == id && dict.has_key(state.pending, id)
    _, _ -> False
  }
  case outcome, id {
    http.SessionGone, _ -> Error("the MCP server ended the session")
    _, None -> announced(state, outcome)
    // A status without a modern JSON-RPC error, or no answer at all: a
    // server that needs `initialize` (2026-07-28 streamable-http, "Backward
    // Compatibility").
    http.Finished, Some(id) | http.Refused(_), Some(id) if probing ->
      forget(state, id)
      |> update_opening(fn(opening) { Opening(..opening, probe: None) })
      |> handshake
    http.Finished, Some(id) ->
      fail(state, id, "the MCP server answered without a response")
    http.Refused(status), Some(id) | http.Challenged(status, _), Some(id) ->
      fail(state, id, "the MCP server answered HTTP " <> int.to_string(status))
    http.TimedOut, Some(id) -> expire(state, id)
    http.Failed(reason), Some(id) -> fail(state, id, reason)
  }
}

/// Reports the client ready once the server took `notifications/initialized`.
fn announced(state: State, outcome: http.Outcome) -> Result(State, String) {
  case state.opening, outcome {
    Some(Opening(announcing: Some(opened), ..)), http.Finished -> {
      let assert Some(Legacy(version)) = state.era
      ready(state, Legacy(version), opened)
    }
    Some(Opening(announcing: Some(_), ..)), http.TimedOut ->
      Error("the MCP server timed out")
    Some(Opening(announcing: Some(_), ..)), http.Failed(reason) -> Error(reason)
    Some(Opening(announcing: Some(_), ..)), http.Refused(status) ->
      Error(
        "the MCP server refused notifications/initialized with HTTP "
        <> int.to_string(status),
      )
    _, _ -> Ok(state)
  }
}

/// Fails one request whose POST ended without its response.
fn fail(state: State, id: Int, reason: String) -> Result(State, String) {
  case dict.get(state.pending, id) {
    Error(Nil) -> Ok(state)
    Ok(Pending(Caller(reply), _)) -> {
      process.send(reply, Error(Lost(reason)))
      Ok(forget(state, id))
    }
    Ok(Pending(Opener, _)) -> Error(reason)
  }
}

/// Answers every waiting request and closes the transport.
fn shut(state: State, failure: StartError) -> Nil {
  dict.each(state.pending, fn(_, pending) {
    case pending.waiter {
      Caller(reply) -> process.send(reply, Error(Lost(failure.reason)))
      Opener -> Nil
    }
  })
  case state.opening {
    Some(opening) -> process.send(opening.started, Error(failure))
    None -> Nil
  }
  case state.listener {
    Listening(worker, _) -> {
      process.unlink(worker)
      process.kill(worker)
    }
    _ -> Nil
  }
  case state.link {
    Web(workers:, ..) ->
      dict.each(workers, fn(_, worker) {
        process.unlink(worker)
        process.kill(worker)
      })
    Pipe(_) | Wire(_) -> Nil
  }
  list.each(state.anonymous_workers, fn(worker) {
    process.unlink(worker)
    process.kill(worker)
  })
  case state.link, state.era {
    Pipe(port), _ -> close_port(port)
    Wire(socket), _ -> unix_socket.close(socket)
    Web(url, headers, auth, Some(session), _), era -> {
      let _ =
        buffered.send(
          network_context.connection_options(),
          "DELETE",
          url,
          post_headers(headers, Some(session), era, [])
            |> bearer(current_token(auth)),
          None,
          buffered.Timeouts(delete_ms, delete_ms),
          follow_redirects: False,
        )
      Nil
    }
    Web(..), _ -> Nil
  }
}

/// The headers of one HTTP request: a 2025-11-25 session's id and version
/// go on every one after `initialize`; `extra` are the message's own.
fn post_headers(
  headers: List(#(String, String)),
  session: Option(String),
  era: Option(Era),
  extra: List(#(String, String)),
) -> List(#(String, String)) {
  let extra = case era {
    Some(Legacy(version)) -> [#("mcp-protocol-version", version), ..extra]
    _ -> extra
  }
  let extra = case session {
    Some(session) -> [#("mcp-session-id", session), ..extra]
    None -> extra
  }
  [
    #("content-type", "application/json"),
    #("accept", "application/json, text/event-stream"),
    ..list.append(extra, headers)
  ]
}

/// Lines longer than this arrive in pieces the client joins. A socket
/// delivers the same pieces: the part of a longer line that ends at its
/// buffer.
const line_bytes = 1_048_576

/// Opens the server's port: newline-delimited frames in, lines out. The
/// calling process owns it.
fn open(
  executable: String,
  arguments: List(String),
  environment: Environment,
) -> Result(Port, String) {
  albedo_ports.start(executable, [
    albedo_ports.Args(arguments),
    albedo_ports.Env(environment),
    albedo_ports.Line(line_bytes),
    albedo_ports.Binary,
    albedo_ports.UseStdio,
    albedo_ports.ExitStatus,
    albedo_ports.Hide,
  ])
}

/// Connects to the server's socket, reading it as the port above is read:
/// only the framing's carrier differs, not its rules. The calling process
/// owns the socket.
fn connect(
  path: String,
  startup_ms: Int,
) -> Result(unix_socket.Socket, String) {
  unix_socket.connect(
    path,
    [
      unix_socket.Local,
      unix_socket.Binary,
      unix_socket.Lines,
      // A socket line is at most its buffer, as a port's is `line_bytes`.
      unix_socket.Buffer(line_bytes),
      unix_socket.Active(True),
    ],
    Some(startup_ms),
  )
}

/// The frame and the newline that ends it, as both local channels send it.
fn frame_line(frame: StringTree) -> BytesTree {
  bytes_tree.from_string_tree(string_tree.append(frame, "\n"))
}

/// The connection after a channel took the frame, or ended because its peer
/// is no longer reading.
fn sent(written: Result(Nil, String), state: State) -> Result(State, String) {
  case written {
    Ok(Nil) -> Ok(state)
    Error(_) -> Error("the MCP server stopped reading")
  }
}

/// Closing the port closes the server's stdin, which ends it.
fn close_port(port: Port) -> Nil {
  albedo_ports.close(port)
}

fn classify(event: albedo_ports.Event) -> Channel {
  case event {
    albedo_ports.LineData(bytes, complete) -> Line(bytes, complete)
    albedo_ports.Exited(status) -> Exited(status)
    _ -> Other
  }
}

fn classify_socket(event: unix_socket.Event) -> Channel {
  case event {
    unix_socket.Received(bytes) -> socket_line(bytes)
    unix_socket.Hangup -> Closed
    unix_socket.Elsewhere -> Other
  }
}

/// A socket line carries its newline, where a port's line arrives without
/// one, so the frame is read with the newline taken off.
fn socket_line(bytes: BitArray) -> Channel {
  let size = bit_array.byte_size(bytes)
  case size {
    0 -> Line(bytes, False)
    _ ->
      case bit_array.slice(bytes, size - 1, 1) {
        Ok(<<0x0A>>) ->
          Line(
            bit_array.slice(bytes, 0, size - 1) |> result.unwrap(bytes),
            True,
          )
        _ -> Line(bytes, False)
      }
  }
}
