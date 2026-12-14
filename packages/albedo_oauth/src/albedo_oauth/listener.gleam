//// The loopback listener for an OAuth sign-in's browser redirect (RFC 8252).
////
//// The flow that calls `listen` owns the listening socket, and a process
//// linked to the flow accepts connections. Each connection is served by its
//// own process linked to that loop. A connection's page is written and the
//// connection closed before its query reaches the flow, so a callback that
//// ends the flow cannot cut its page off. `close` closes only the listening
//// socket; connections already accepted finish. A killed or crashed flow
//// takes the loop and its connections with it.

import albedo_clock
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri

/// How long one connection may take to send its request.
const request_ms = 10_000

/// A loopback callback listener. The calling flow owns the listening
/// socket, so the socket closes when the flow ends or is killed.
pub opaque type Listener {
  Listener(sockets: List(Socket), port: Int)
}

/// One callback page body: plain text that the listener wraps in a minimal
/// HTML document, or a complete HTML document written as it is.
pub type Page {
  Text(String)
  Html(String)
}

/// What the browser shows once its redirect arrives. Plain text is written
/// into an HTML paragraph as it is, so it must not hold markup it does not mean.
pub type Pages {
  Pages(
    /// The page title for plain text and error responses.
    title: String,
    /// Shown when the redirect carries a `code`.
    completed: Page,
    /// Shown when it does not, such as when it carries an `error`.
    failed: Page,
  )
}

/// Why the listener could not open: the error `gen_tcp` or `inet` reported,
/// such as `eaddrinuse` or `eacces`.
pub type ListenError {
  ListenError(reason: Atom)
}

/// Serve `path` on 127.0.0.1, sending each callback's query to `callbacks`
/// after its page is written. A busy port moves to an ephemeral one unless
/// `fixed`; any other bind failure is reported. For a `localhost` redirect it
/// also serves ::1 on the same port when the machine has it: a browser may
/// resolve `localhost` to ::1 first, and one that does not fall back to
/// 127.0.0.1 would otherwise never deliver the callback.
pub fn listen(
  host host: String,
  port port: Int,
  fixed fixed: Bool,
  path path: String,
  pages pages: Pages,
  callbacks callbacks: Subject(Dict(String, String)),
) -> Result(Listener, ListenError) {
  let on = fn(address) {
    [
      Binary,
      Active(False),
      Ip(address),
      Reuseaddr(True),
      Packet(HttpBin),
      SendTimeout(request_ms),
    ]
  }
  let options = on(to_dynamic(#(127, 0, 0, 1)))
  let bound = case tcp_listen(port, options) {
    Error(reason) ->
      case !fixed && reason == atom.to_dynamic(atom.create("eaddrinuse")) {
        True -> tcp_listen(0, options)
        False -> Error(reason)
      }
    listening -> listening
  }
  use socket <- result.try(result.map_error(bound, listen_error))
  case sockname(socket) {
    Error(reason) -> {
      tcp_close(socket)
      Error(listen_error(reason))
    }
    Ok(#(_, bound)) -> {
      let sockets = case host {
        "localhost" ->
          case
            tcp_listen(bound, [
              Inet6,
              ..on(to_dynamic(#(0, 0, 0, 0, 0, 0, 0, 1)))
            ])
          {
            Ok(loopback6) -> [socket, loopback6]
            Error(_) -> [socket]
          }
        _ -> [socket]
      }
      // Linked, so each dies with the flow. Closing a socket ends its loop.
      list.each(sockets, fn(socket) {
        process.spawn(fn() { accept(socket, path, pages, callbacks) })
      })
      Ok(Listener(sockets, bound))
    }
  }
}

/// The port the listener is bound to.
pub fn port(listener: Listener) -> Int {
  listener.port
}

/// Close the listening socket and so stop accepting. Connections already
/// accepted still finish their responses.
pub fn close(listener: Listener) -> Nil {
  list.each(listener.sockets, tcp_close)
}

/// A reason that is not an atom, which these calls do not give, reads as
/// `unknown`.
fn listen_error(reason: Dynamic) -> ListenError {
  ListenError(
    decode.run(reason, atom.decoder())
    |> result.unwrap(atom.create("unknown")),
  )
}

/// Hand each connection to a linked process of its own until the listening
/// socket closes. A killed flow kills this loop and its connections.
fn accept(
  socket: Socket,
  path: String,
  pages: Pages,
  callbacks: Subject(Dict(String, String)),
) -> Nil {
  case tcp_accept(socket) {
    Error(_) -> Nil
    Ok(connection) -> {
      let handler =
        process.spawn(fn() { respond(connection, path, pages, callbacks) })
      case tcp_controlling_process(connection, handler) == ok() {
        True -> Nil
        False -> {
          tcp_close(connection)
          Nil
        }
      }
      accept(socket, path, pages, callbacks)
    }
  }
}

/// Answer one request. A callback reaches the flow only after its page is
/// written and the connection closed, so the flow cannot cut the page off.
fn respond(
  connection: Socket,
  path: String,
  pages: Pages,
  callbacks: Subject(Dict(String, String)),
) -> Nil {
  let deadline = albedo_clock.monotonic_ms() + request_ms
  let #(status, content, query) = case read_target(connection, deadline) {
    Error(Nil) -> #(400, Text("Bad request."), None)
    Ok(target) -> route_target(target, path, pages)
  }
  tcp_send(connection, page(pages.title, status, content))
  tcp_close(connection)
  case query {
    Some(query) -> process.send(callbacks, query)
    None -> Nil
  }
}

fn route_target(
  target: String,
  path: String,
  pages: Pages,
) -> #(Int, Page, Option(Dict(String, String))) {
  let #(requested, raw_query) = case string.split_once(target, "?") {
    Ok(#(requested, raw_query)) -> #(requested, raw_query)
    Error(Nil) -> #(target, "")
  }
  use <- bool.guard(when: requested != path, return: #(
    404,
    Text("Not found."),
    None,
  ))
  let query = parse_query(raw_query)
  #(
    200,
    case dict.has_key(query, "code") {
      True -> pages.completed
      False -> pages.failed
    },
    Some(query),
  )
}

/// The target of a `GET` request in origin form, its headers skipped.
fn read_target(connection: Socket, deadline: Int) -> Result(String, Nil) {
  let request = {
    use kind <- decode.field(0, atom.decoder())
    use method <- decode.field(1, decode.dynamic)
    use form <- decode.subfield([2, 0], atom.decoder())
    use target <- decode.subfield([2, 1], decode.string)
    decode.success(#(kind, method, form, target))
  }
  use packet <- result.try(
    tcp_recv(connection, 0, remaining(deadline)) |> result.replace_error(Nil),
  )
  use #(kind, method, form, target) <- result.try(
    decode.run(packet, request) |> result.replace_error(Nil),
  )
  case
    kind == atom.create("http_request")
    && method == atom.to_dynamic(atom.create("GET"))
    && form == atom.create("abs_path")
  {
    True -> {
      skip_headers(connection, deadline)
      Ok(target)
    }
    False -> Error(Nil)
  }
}

/// Read up to the end of the headers, or until reading fails.
fn skip_headers(connection: Socket, deadline: Int) -> Nil {
  case tcp_recv(connection, 0, remaining(deadline)) {
    Ok(packet) ->
      case packet == atom.to_dynamic(atom.create("http_eoh")) {
        True -> Nil
        False -> skip_headers(connection, deadline)
      }
    Error(_) -> Nil
  }
}

fn remaining(deadline: Int) -> Int {
  int.max(deadline - albedo_clock.monotonic_ms(), 0)
}

fn page(title: String, status: Int, content: Page) -> String {
  let body = case content {
    Text(text) ->
      "<!doctype html><meta charset=utf-8><title>"
      <> title
      <> "</title><p>"
      <> text
      <> "</p>"
    Html(document) -> document
  }
  let reason = case status {
    200 -> "OK"
    404 -> "Not Found"
    _ -> "Bad Request"
  }
  "HTTP/1.1 "
  <> int.to_string(status)
  <> " "
  <> reason
  <> "\r\ncontent-type: text/html; charset=utf-8\r\ncontent-length: "
  <> int.to_string(string.code_unit_size(body))
  <> "\r\nconnection: close\r\n\r\n"
  <> body
}

/// The `gen_tcp` socket options the listener uses, as OTP spells them.
/// Accepted connections inherit them.
type SocketOption {
  Binary
  Active(Bool)
  Inet6
  /// An IPv4 or IPv6 address tuple.
  Ip(Dynamic)
  Reuseaddr(Bool)
  Packet(PacketType)
  SendTimeout(Int)
}

type PacketType {
  HttpBin
}

type Socket

@external(erlang, "gleam_stdlib", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "gen_tcp", "listen")
fn tcp_listen(port: Int, options: List(SocketOption)) -> Result(Socket, Dynamic)

@external(erlang, "inet", "sockname")
fn sockname(socket: Socket) -> Result(#(Dynamic, Int), Dynamic)

@external(erlang, "gen_tcp", "accept")
fn tcp_accept(socket: Socket) -> Result(Socket, Dynamic)

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

// These return `ok` or `{error, Reason}`, so callers compare with `ok()`
// or ignore the result.
@external(erlang, "gen_tcp", "controlling_process")
fn tcp_controlling_process(socket: Socket, pid: Pid) -> Dynamic

@external(erlang, "gen_tcp", "recv")
fn tcp_recv(
  socket: Socket,
  length: Int,
  timeout: Int,
) -> Result(Dynamic, Dynamic)

@external(erlang, "gen_tcp", "send")
fn tcp_send(socket: Socket, data: String) -> Dynamic

@external(erlang, "gen_tcp", "close")
fn tcp_close(socket: Socket) -> Dynamic

/// The fields of a query, the last of repeated names kept. A malformed
/// query has none.
pub fn parse_query(query: String) -> Dict(String, String) {
  uri.parse_query(query) |> result.unwrap([]) |> dict.from_list
}

/// The parameters an authorization response answers with.
const answer_parameters = ["code", "state", "error", "iss"]

/// The fields of an authorization response's query, or Error when it is
/// malformed or repeats `code`, `state`, `error` or `iss`, which OAuth 2.1
/// section 3.1 says a response must not.
pub fn answer_query(query: String) -> Result(Dict(String, String), Nil) {
  use pairs <- result.try(uri.parse_query(query))
  let names = list.map(pairs, fn(pair) { pair.0 })
  let repeated =
    list.any(answer_parameters, fn(name) {
      list.count(names, fn(found) { found == name }) > 1
    })
  use <- bool.guard(when: repeated, return: Error(Nil))
  Ok(dict.from_list(pairs))
}
