//// One MCP server connection: a process that owns its transport, numbers
//// albedo's requests, matches their responses, and answers what the server
//// asks. Over stdio the process owns the server's port; over streamable HTTP
//// each message goes out as its own POST from a linked worker, which reads
//// the JSON or SSE response and hands the messages back.

import albedo/actor_call
import albedo/clock
import albedo/harness/extensions/mcp/jsonrpc.{type Incoming, type Rejection}
import albedo/openai_api/sse
import albedo/openai_api/transport
import gleam/bit_array
import gleam/bytes_tree.{type BytesTree}
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree.{type StringTree}

/// What albedo offers in `initialize`; the server answers with the one it
/// speaks, which must be in `supported`.
const offered = "2025-11-25"

const supported = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

/// The most one message may take: a stdio line, a JSON body, or an SSE event.
const max_message_bytes = 16_777_216

/// Pages a list may take before the server's cursor is not believed.
const max_pages = 100

/// How long closing an HTTP session waits for its DELETE.
const delete_ms = 1500

pub type Transport {
  /// A server run as `executable arguments` with exactly `environment`.
  Stdio(executable: String, arguments: List(String), environment: Environment)
  /// A streamable HTTP endpoint and the headers every request carries.
  Http(url: String, headers: List(#(String, String)))
}

/// An Erlang port environment: names to values, or to `false` to unset.
pub type Environment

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
}

pub opaque type Client {
  Client(subject: Subject(Message), pid: Pid, capabilities: Dynamic)
}

type Port

type PortMessage {
  Line(bytes: BitArray, complete: Bool)
  Exited(status: Int)
  Other
}

type Message {
  Call(
    method: String,
    params: String,
    timeout: Int,
    reply: Subject(Result(Dynamic, Failure)),
  )
  Expired(id: Int)
  Close
  FromPort(PortMessage)
  /// The session id an HTTP response assigned.
  Session(id: String)
  Received(messages: List(Incoming))
  /// A worker finished its POST; `id` is the request it carried, if any.
  Posted(id: Option(Int), outcome: Result(Nil, Delivery))
}

/// Why a POST did not deliver its message.
type Delivery {
  Failed(reason: String)
  /// The server no longer knows the session (404); it must start again.
  SessionGone
}

type Waiter {
  Caller(reply: Subject(Result(Dynamic, Failure)))
  Handshake(started: Subject(Result(#(Subject(Message), Dynamic), String)))
}

type Pending {
  Pending(waiter: Waiter, timer: process.Timer)
}

type Link {
  Pipe(port: Port, partial: BytesTree, size: Int)
  Web(
    url: String,
    headers: List(#(String, String)),
    session: Option(String),
    version: Option(String),
    workers: Dict(Int, Pid),
  )
}

type State {
  State(
    subject: Subject(Message),
    link: Link,
    next_id: Int,
    pending: Dict(Int, Pending),
    /// Over HTTP, the starter waiting for `notifications/initialized` to be
    /// accepted, so no request can overtake it.
    announcing: Option(Ready),
  )
}

type Ready {
  Ready(
    started: Subject(Result(#(Subject(Message), Dynamic), String)),
    capabilities: Dynamic,
  )
}

/// Connects and completes the `initialize` handshake within `startup_ms`.
/// The client process is not linked to the caller; `close` ends it.
pub fn start(transport: Transport, startup_ms: Int) -> Result(Client, String) {
  let started = process.new_subject()
  let pid = process.spawn_unlinked(fn() { run(transport, startup_ms, started) })
  let monitor = process.monitor(pid)
  let outcome =
    process.new_selector()
    |> process.select(started)
    |> process.select_specific_monitor(monitor, fn(_) {
      Error("the MCP client exited")
    })
    |> process.selector_receive(clock.delay_ms(startup_ms) + 250)
  case outcome {
    Ok(Ok(#(subject, capabilities))) -> {
      process.demonitor_process(monitor)
      Ok(Client(subject, pid, capabilities))
    }
    Ok(Error(reason)) -> {
      stop(pid, monitor, started)
      Error(reason)
    }
    Error(Nil) -> {
      stop(pid, monitor, started)
      Error("the MCP server did not initialize in time")
    }
  }
}

/// Kills a client that failed to start, and drops a ready message it sent
/// first, so nothing stray stays in the caller's mailbox.
fn stop(
  pid: Pid,
  monitor: process.Monitor,
  started: Subject(Result(#(Subject(Message), Dynamic), String)),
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

/// The client's process, for monitoring.
pub fn pid(client: Client) -> Pid {
  client.pid
}

/// The capabilities the server declared in `initialize`.
pub fn capabilities(client: Client) -> Dynamic {
  client.capabilities
}

/// Sends one request with `params` (a JSON object's text) and waits for its
/// result up to `timeout` ms, after which the server is told it is cancelled.
pub fn request(
  client: Client,
  method: String,
  params: String,
  timeout: Int,
) -> Result(Dynamic, Failure) {
  let wait = clock.delay_ms(timeout) + 1000
  case
    actor_call.try_call(client.subject, wait, fn(reply) {
      Call(method, params, timeout, reply)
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
  started: Subject(Result(#(Subject(Message), Dynamic), String)),
) -> Nil {
  let subject = process.new_subject()
  let link = case transport {
    Stdio(executable, arguments, environment) ->
      open(executable, arguments, environment)
      |> result.map(fn(port) { Pipe(port, bytes_tree.new(), 0) })
    Http(url, headers) -> Ok(Web(url, headers, None, None, dict.new()))
  }
  case link {
    Error(reason) -> process.send(started, Error(reason))
    Ok(link) -> {
      let state = State(subject, link, 0, dict.new(), None)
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
      case
        send_request(
          state,
          Handshake(started),
          "initialize",
          params,
          startup_ms,
        )
      {
        Ok(state) -> loop(state)
        Error(_) ->
          process.send(started, Error("the MCP server could not be reached"))
      }
    }
  }
}

fn loop(state: State) -> Nil {
  let selector =
    process.new_selector()
    |> process.select(state.subject)
  let selector = case state.link {
    Pipe(port, ..) ->
      process.select_other(selector, fn(message) {
        FromPort(classify(port, message))
      })
    Web(..) -> selector
  }
  case handle(state, process.selector_receive_forever(selector)) {
    Ok(state) -> loop(state)
    Error(reason) -> shut(state, reason)
  }
}

/// Handles one message; an Error ends the connection for that reason.
fn handle(state: State, message: Message) -> Result(State, String) {
  case message {
    Call(method, params, timeout, reply) ->
      send_request(state, Caller(reply), method, params, timeout)
    Expired(id) -> expire(state, id)
    Close -> Error("the MCP connection closed")
    FromPort(Line(bytes, complete)) -> line(state, bytes, complete)
    FromPort(Exited(status)) ->
      Error("the MCP server exited with status " <> int.to_string(status))
    FromPort(Other) -> Ok(state)
    Session(id) ->
      case state.link {
        Web(..) as web ->
          Ok(State(..state, link: Web(..web, session: Some(id))))
        Pipe(..) -> Ok(state)
      }
    Received(messages) -> list.try_fold(messages, state, receive)
    Posted(id, outcome) -> posted(state, id, outcome)
  }
}

fn send_request(
  state: State,
  waiter: Waiter,
  method: String,
  params: String,
  timeout: Int,
) -> Result(State, String) {
  let id = state.next_id
  let timer = clock.send_after(state.subject, timeout, Expired(id))
  let state =
    State(
      ..state,
      next_id: id + 1,
      pending: dict.insert(state.pending, id, Pending(waiter, timer)),
    )
  send(state, Some(id), jsonrpc.request(id, method, params), timeout)
}

/// Sends one frame. Over HTTP a worker posts it; `id` is the request it
/// carries, whose response the worker waits for.
fn send(
  state: State,
  id: Option(Int),
  frame: StringTree,
  timeout: Int,
) -> Result(State, String) {
  case state.link {
    Pipe(port, ..) ->
      case send_line(port, frame) {
        Ok(Nil) -> Ok(state)
        Error(Nil) -> Error("the MCP server stopped reading")
      }
    Web(url, headers, session, version, workers) as web -> {
      let owner = state.subject
      let headers = request_headers(headers, session, version)
      let worker =
        process.spawn(fn() {
          post(owner, url, headers, session != None, frame, id, timeout)
        })
      case id {
        Some(id) ->
          Ok(
            State(
              ..state,
              link: Web(..web, workers: dict.insert(workers, id, worker)),
            ),
          )
        None -> Ok(state)
      }
    }
  }
}

fn notify(
  state: State,
  method: String,
  params: json.Json,
) -> Result(State, String) {
  send(state, None, jsonrpc.notification(method, params), 10_000)
}

fn expire(state: State, id: Int) -> Result(State, String) {
  case dict.get(state.pending, id) {
    Error(Nil) -> Ok(state)
    Ok(Pending(Handshake(_), _)) ->
      Error("the MCP server did not initialize in time")
    Ok(Pending(Caller(reply), _)) -> {
      process.send(reply, Error(Timeout))
      let state = abandon(forget(state, id), id)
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
    Pipe(..) -> state
  }
}

fn line(
  state: State,
  bytes: BitArray,
  complete: Bool,
) -> Result(State, String) {
  let assert Pipe(port, partial, size) = state.link
  let size = size + bit_array.byte_size(bytes)
  use <- guard(size > max_message_bytes, "the MCP server sent a line too long")
  let partial = bytes_tree.append(partial, bytes)
  case complete {
    False -> Ok(State(..state, link: Pipe(port, partial, size)))
    True -> {
      let state = State(..state, link: Pipe(port, bytes_tree.new(), 0))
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
          process.send(reply, result.map_error(outcome, rejected))
          Ok(forget(state, id))
        }
        Ok(Pending(Handshake(started), _)) ->
          initialized(forget(state, id), started, outcome)
      }
    jsonrpc.Request(id, "ping") ->
      send(state, None, jsonrpc.result(id, json.object([])), 10_000)
    jsonrpc.Request(id, method) ->
      send(
        state,
        None,
        jsonrpc.error(
          id,
          jsonrpc.method_not_found,
          "Method not found: " <> method,
        ),
        10_000,
      )
    jsonrpc.Notification(_) -> Ok(state)
  }
}

fn rejected(rejection: Rejection) -> Failure {
  Rejected(rejection.code, rejection.message)
}

fn initialized(
  state: State,
  started: Subject(Result(#(Subject(Message), Dynamic), String)),
  outcome: Result(Dynamic, Rejection),
) -> Result(State, String) {
  let decoder = {
    use version <- decode.field("protocolVersion", decode.string)
    use capabilities <- decode.optional_field(
      "capabilities",
      dynamic.properties([]),
      decode.dynamic,
    )
    decode.success(#(version, capabilities))
  }
  let accepted = case outcome {
    Error(rejection) ->
      Error("the MCP server refused to initialize: " <> rejection.message)
    Ok(value) ->
      case decode.run(value, decoder) {
        Error(_) ->
          Error("the MCP server answered initialize without a protocol version")
        Ok(#(version, capabilities)) ->
          case list.contains(supported, version) {
            True -> Ok(#(version, capabilities))
            False ->
              Error("the MCP server speaks unsupported protocol " <> version)
          }
      }
  }
  case accepted {
    Error(reason) -> {
      process.send(started, Error(reason))
      Error(reason)
    }
    Ok(#(version, capabilities)) -> {
      let state = case state.link {
        Web(..) as web ->
          State(
            ..state,
            link: Web(..web, version: Some(version)),
            announcing: Some(Ready(started, capabilities)),
          )
        Pipe(..) -> {
          process.send(started, Ok(#(state.subject, capabilities)))
          state
        }
      }
      notify(state, "notifications/initialized", json.object([]))
    }
  }
}

fn posted(
  state: State,
  id: Option(Int),
  outcome: Result(Nil, Delivery),
) -> Result(State, String) {
  let state = case id, state.link {
    Some(id), Web(workers:, ..) as web ->
      State(..state, link: Web(..web, workers: dict.delete(workers, id)))
    _, _ -> state
  }
  case outcome, id {
    Error(SessionGone), _ -> Error("the MCP server ended the session")
    _, None -> announced(state, outcome)
    Ok(Nil), Some(id) ->
      fail(state, id, "the MCP server answered without a response")
    Error(Failed(reason)), Some(id) -> fail(state, id, reason)
  }
}

/// Reports the client ready once the server took `notifications/initialized`.
fn announced(
  state: State,
  outcome: Result(Nil, Delivery),
) -> Result(State, String) {
  case state.announcing, outcome {
    None, _ -> Ok(state)
    Some(Ready(started, capabilities)), Ok(Nil) -> {
      process.send(started, Ok(#(state.subject, capabilities)))
      Ok(State(..state, announcing: None))
    }
    Some(_), Error(Failed(reason)) -> Error(reason)
    Some(_), Error(SessionGone) -> Error("the MCP server ended the session")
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
    Ok(Pending(Handshake(_), _)) -> Error(reason)
  }
}

/// Answers every waiting request and closes the transport.
fn shut(state: State, reason: String) -> Nil {
  dict.each(state.pending, fn(_, pending) {
    case pending.waiter {
      Caller(reply) -> process.send(reply, Error(Lost(reason)))
      Handshake(started) -> process.send(started, Error(reason))
    }
  })
  case state.announcing {
    Some(Ready(started, _)) -> process.send(started, Error(reason))
    None -> Nil
  }
  case state.link {
    Pipe(port, ..) -> close_port(port)
    Web(url, headers, Some(session), version, _) -> {
      let _ =
        http_request(
          atom.create("delete"),
          url,
          request_headers(headers, Some(session), version),
          atom.create("none"),
          delete_ms,
          delete_ms,
        )
      Nil
    }
    Web(..) -> Nil
  }
}

fn request_headers(
  headers: List(#(String, String)),
  session: Option(String),
  version: Option(String),
) -> List(#(String, String)) {
  let extra = case session {
    Some(session) -> [#("mcp-session-id", session)]
    None -> []
  }
  let extra = case version {
    Some(version) -> [#("mcp-protocol-version", version), ..extra]
    None -> extra
  }
  [
    #("content-type", "application/json"),
    #("accept", "application/json, text/event-stream"),
    ..list.append(extra, headers)
  ]
}

/// One POST and its response, reported to `owner` as the messages it
/// carried and then `Posted`. A request's worker stops reading once its
/// response arrived.
fn post(
  owner: Subject(Message),
  url: String,
  headers: List(#(String, String)),
  in_session: Bool,
  frame: StringTree,
  id: Option(Int),
  timeout: Int,
) -> Nil {
  let deadline = clock.monotonic_ms() + clock.delay_ms(timeout)
  let outcome = case transport.open(url, headers, frame, timeout) {
    Error(error) -> Error(Failed(describe(error)))
    Ok(connection) -> {
      let outcome = respond(owner, connection, deadline, in_session, id)
      transport.close(connection)
      outcome
    }
  }
  process.send(owner, Posted(id, outcome))
}

fn respond(
  owner: Subject(Message),
  connection: transport.Connection,
  deadline: Int,
  in_session: Bool,
  id: Option(Int),
) -> Result(Nil, Delivery) {
  use message <- result.try(next(connection, deadline))
  case message {
    transport.Data(..) ->
      Error(Failed("the MCP server sent data before headers"))
    transport.Headers(status, headers, final) -> {
      case list.key_find(headers, "mcp-session-id") {
        Ok(session) -> process.send(owner, Session(session))
        Error(Nil) -> Nil
      }
      let content = list.key_find(headers, "content-type") |> result.unwrap("")
      case status {
        404 if in_session -> Error(SessionGone)
        _ if status < 200 || status >= 300 ->
          Error(Failed("the MCP server answered HTTP " <> int.to_string(status)))
        _ if final -> Ok(Nil)
        _ ->
          case string.contains(string.lowercase(content), "text/event-stream") {
            True ->
              events(
                owner,
                connection,
                deadline,
                id,
                sse.new(max_message_bytes),
              )
            False -> body(owner, connection, deadline, bytes_tree.new(), 0)
          }
      }
    }
  }
}

fn body(
  owner: Subject(Message),
  connection: transport.Connection,
  deadline: Int,
  collected: BytesTree,
  size: Int,
) -> Result(Nil, Delivery) {
  use message <- result.try(next(connection, deadline))
  case message {
    transport.Headers(..) -> Error(Failed("the MCP server sent headers twice"))
    transport.Data(bytes, final) -> {
      let size = size + bit_array.byte_size(bytes)
      let collected = bytes_tree.append(collected, bytes)
      case size > max_message_bytes, final {
        True, _ -> Error(Failed("the MCP response is too large"))
        False, False -> body(owner, connection, deadline, collected, size)
        False, True ->
          case bit_array.to_string(bytes_tree.to_bit_array(collected)) {
            Ok("") -> Ok(Nil)
            Ok(text) -> {
              let _ = deliver(owner, text, None)
              Ok(Nil)
            }
            Error(Nil) -> Error(Failed("the MCP response is not UTF-8"))
          }
      }
    }
  }
}

fn events(
  owner: Subject(Message),
  connection: transport.Connection,
  deadline: Int,
  id: Option(Int),
  parser: sse.Parser,
) -> Result(Nil, Delivery) {
  use message <- result.try(next(connection, deadline))
  case message {
    transport.Headers(..) -> Error(Failed("the MCP server sent headers twice"))
    transport.Data(bytes, final) -> {
      use #(parser, frames) <- result.try(
        sse.feed(parser, bytes)
        |> result.replace_error(Failed("the MCP event stream is malformed")),
      )
      use frames <- result.try(case final {
        False -> Ok(frames)
        True ->
          sse.finish(parser)
          |> result.map(list.append(frames, _))
          |> result.replace_error(Failed("the MCP event stream is malformed"))
      })
      let answered =
        list.any(frames, fn(frame) {
          case frame.name, frame.data {
            "", "" | "message", "" -> False
            "", data | "message", data -> deliver(owner, data, id)
            _, _ -> False
          }
        })
      case answered || final {
        True -> Ok(Nil)
        False -> events(owner, connection, deadline, id, parser)
      }
    }
  }
}

/// Hands the messages in `text` to the owner; True when one answers `id`.
fn deliver(owner: Subject(Message), text: String, id: Option(Int)) -> Bool {
  case jsonrpc.decode(text) {
    Error(Nil) -> False
    Ok(messages) -> {
      process.send(owner, Received(messages))
      list.any(messages, fn(message) {
        case message, id {
          jsonrpc.Response(answered, _), Some(id) -> answered == id
          _, _ -> False
        }
      })
    }
  }
}

fn next(
  connection: transport.Connection,
  deadline: Int,
) -> Result(transport.Message, Delivery) {
  transport.receive_until(connection, deadline)
  |> result.map_error(fn(error) { Failed(describe(error)) })
}

fn describe(error: transport.Error) -> String {
  case error {
    transport.InvalidUrl -> "the MCP server URL is invalid"
    transport.TransportError(reason) -> reason
    transport.RequestRefused(reason) -> reason
    transport.TimedOut -> "the MCP server timed out"
  }
}

@external(erlang, "albedo_mcp_stdio", "open")
fn open(
  executable: String,
  arguments: List(String),
  environment: Environment,
) -> Result(Port, String)

@external(erlang, "albedo_mcp_stdio", "send")
fn send_line(port: Port, frame: StringTree) -> Result(Nil, Nil)

@external(erlang, "albedo_mcp_stdio", "close")
fn close_port(port: Port) -> Nil

@external(erlang, "albedo_mcp_stdio", "classify")
fn classify(port: Port, message: Dynamic) -> PortMessage

@external(erlang, "albedo_http", "request")
fn http_request(
  method: Atom,
  url: String,
  headers: List(#(String, String)),
  body: Atom,
  timeout: Int,
  connect: Int,
) -> Dynamic
