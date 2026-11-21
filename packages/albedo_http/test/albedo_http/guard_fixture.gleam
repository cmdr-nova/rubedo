//// A disposable loopback peer that counts connections, complete requests,
//// received bytes and closes. Accept, guard admission and close are
//// synchronized by messages, not sleeps.

import albedo_http/loopback.{type Socket}
import albedo_protect
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/result
import gleam/string

pub type Mode {
  /// Answer every request on a connection.
  KeepAlive
  /// Close the first connection when its second request arrives.
  DropSecond
}

pub opaque type Fixture {
  Fixture(
    server: Subject(Message),
    acceptor: Pid,
    listener: Socket,
    port: Int,
    events: Subject(String),
  )
}

type Message {
  Connected(handler: Pid)
  Received(bytes: Int)
  Requested
  Closed
  Stats(reply: Subject(#(Int, Int, Int)))
  Stop(reply: Subject(Nil))
  Await(count: Count, at_least: Int, reply: Subject(Bool))
  Ignored
}

type Count {
  Connections
  Requests
  Closes
}

type Tally {
  Tally(
    connections: Int,
    requests: Int,
    bytes: Int,
    closed: Int,
    handlers: List(Pid),
  )
}

/// The longest wait for an event the test expects.
const event_wait_ms = 10_000

/// Starts a peer, owned by the calling process, which also records the
/// fixture's events.
pub fn start(mode: Mode) -> Fixture {
  let assert Ok(listener) =
    loopback.listen(0, [
      loopback.Binary,
      loopback.Ip(loopback.v4()),
      loopback.Active(False),
      loopback.Packet(loopback.Raw),
      loopback.Reuseaddr(True),
    ])
  let ready = process.new_subject()
  process.spawn_unlinked(fn() {
    let messages = process.new_subject()
    process.send(ready, messages)
    process.trap_exits(True)
    let selector =
      process.new_selector()
      |> process.select(messages)
      |> process.select_trapped_exits(fn(_) { Ignored })
    serve(selector, Tally(0, 0, 0, 0, []), [])
  })
  let assert Ok(server) = process.receive(ready, event_wait_ms)
  let acceptor =
    process.spawn_unlinked(fn() { accept(listener, server, mode, 1) })
  Fixture(
    server:,
    acceptor:,
    listener:,
    port: loopback.port(listener),
    events: process.new_subject(),
  )
}

pub fn url(fixture: Fixture) -> String {
  "http://127.0.0.1:" <> int.to_string(fixture.port) <> "/guard"
}

/// Ends the peer and every connection it holds.
pub fn stop(fixture: Fixture) -> Nil {
  process.kill(fixture.acceptor)
  let _ = loopback.close(fixture.listener)
  call(fixture, Stop)
}

/// Waits for the peer to have accepted `count` connections.
pub fn connected(fixture: Fixture, count: Int) -> Bool {
  call(fixture, Await(Connections, count, _))
}

/// Waits for the peer to have closed `count` connections.
pub fn closed(fixture: Fixture, count: Int) -> Bool {
  call(fixture, Await(Closes, count, _))
}

/// Waits for the peer to have read `count` complete requests.
pub fn requested(fixture: Fixture, count: Int) -> Bool {
  call(fixture, Await(Requests, count, _))
}

/// Connections, complete requests and bytes received so far.
pub fn stats(fixture: Fixture) -> #(Int, Int, Int) {
  call(fixture, Stats)
}

/// Records `event` for `events`. Only the process that started the
/// fixture may record.
pub fn record(fixture: Fixture, event: String) -> Nil {
  process.send(fixture.events, event)
}

/// The events recorded since the last call, oldest first.
pub fn events(fixture: Fixture) -> List(String) {
  drain(fixture.events, [])
}

fn drain(events: Subject(String), seen: List(String)) -> List(String) {
  case process.receive(events, 0) {
    Ok(event) -> drain(events, [event, ..seen])
    Error(Nil) -> list.reverse(seen)
  }
}

/// A guard that raises.
pub fn raise_guard() -> Result(Nil, String) {
  panic as "secret exception detail"
}

/// Forces a send failure after a healthy pooled socket has been acquired:
/// closes the calling process's socket to the peer. The trusted guard can
/// affect its own socket; this does not fake transport.
pub fn close_client_socket(fixture: Fixture) -> Result(Nil, String) {
  let owner = loopback.dynamic_of(#(atom.create("connected"), process.self()))
  let peer = loopback.dynamic_of(Ok(#(#(127, 0, 0, 1), fixture.port)))
  let assert [socket] =
    list.filter(ports(), fn(port) {
      port_info(port, atom.create("connected")) == owner
      && albedo_protect.rescue(fn() { peername(port) }) == Ok(peer)
    })
  let assert Ok(Nil) = loopback.ok_or_error(loopback.close(socket))
  Ok(Nil)
}

fn call(fixture: Fixture, message: fn(Subject(a)) -> Message) -> a {
  process.call(fixture.server, event_wait_ms, message)
}

fn serve(
  selector: process.Selector(Message),
  tally: Tally,
  waiting: List(#(Count, Int, Subject(Bool))),
) -> Nil {
  case process.selector_receive_forever(selector) {
    Connected(handler) -> {
      process.link(handler)
      notify(
        selector,
        Tally(..tally, connections: tally.connections + 1, handlers: [
          handler,
          ..tally.handlers
        ]),
        waiting,
      )
    }
    Received(bytes) ->
      notify(selector, Tally(..tally, bytes: tally.bytes + bytes), waiting)
    Requested ->
      notify(selector, Tally(..tally, requests: tally.requests + 1), waiting)
    Closed ->
      notify(selector, Tally(..tally, closed: tally.closed + 1), waiting)
    Ignored -> serve(selector, tally, waiting)
    Stats(reply) -> {
      process.send(reply, #(tally.connections, tally.requests, tally.bytes))
      serve(selector, tally, waiting)
    }
    Stop(reply) -> {
      list.each(tally.handlers, process.kill)
      process.send(reply, Nil)
    }
    Await(count, at_least, reply) ->
      notify(selector, tally, [#(count, at_least, reply), ..waiting])
  }
}

fn notify(
  selector: process.Selector(Message),
  tally: Tally,
  waiting: List(#(Count, Int, Subject(Bool))),
) -> Nil {
  let waiting =
    list.filter(waiting, fn(wait) {
      let #(count, at_least, reply) = wait
      let current = case count {
        Connections -> tally.connections
        Requests -> tally.requests
        Closes -> tally.closed
      }
      case current >= at_least {
        True -> {
          process.send(reply, True)
          False
        }
        False -> True
      }
    })
  serve(selector, tally, waiting)
}

fn accept(
  listener: Socket,
  server: Subject(Message),
  mode: Mode,
  connection: Int,
) -> Nil {
  case loopback.accept(listener) {
    Ok(socket) -> {
      let started = process.new_subject()
      let handler =
        process.spawn_unlinked(fn() {
          let given = process.new_subject()
          process.send(started, given)
          let socket = process.receive_forever(given)
          request(socket, server, mode, connection, 1, <<>>)
        })
      let assert Ok(given) = process.receive(started, event_wait_ms)
      let assert Ok(Nil) = loopback.controlling_process(socket, handler)
      process.send(server, Connected(handler))
      process.send(given, socket)
      accept(listener, server, mode, connection + 1)
    }
    Error(_) -> Nil
  }
}

fn request(
  socket: Socket,
  server: Subject(Message),
  mode: Mode,
  connection: Int,
  number: Int,
  buffer: BitArray,
) -> Nil {
  case complete(buffer) {
    Ok(rest) -> {
      process.send(server, Requested)
      case mode, connection, number {
        DropSecond, 1, 2 -> close(socket, server)
        _, _, _ -> {
          let assert Ok(Nil) =
            loopback.send(socket, <<
              "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok",
            >>)
          request(socket, server, mode, connection, number + 1, rest)
        }
      }
    }
    Error(Nil) ->
      case loopback.recv(socket, 0, event_wait_ms) {
        Ok(bytes) -> {
          process.send(server, Received(bit_array.byte_size(bytes)))
          request(socket, server, mode, connection, number, <<
            buffer:bits,
            bytes:bits,
          >>)
        }
        Error(_) -> close(socket, server)
      }
  }
}

/// The bytes after the first complete request in `buffer`, or `Error` when
/// it does not hold one yet.
fn complete(buffer: BitArray) -> Result(BitArray, Nil) {
  use end <- result.try(head_end(buffer, 0))
  let assert Ok(head) = bit_array.slice(buffer, 0, end)
  let assert Ok(head) = bit_array.to_string(head)
  let assert [length] =
    string.split(head, "\r\n")
    |> list.filter_map(fn(line) {
      case string.split_once(line, ":") {
        Ok(#(name, value)) ->
          case string.lowercase(name) {
            "content-length" -> int.parse(string.trim(value))
            _ -> Error(Nil)
          }
        Error(Nil) -> Error(Nil)
      }
    })
  let body_start = end + 4
  let size = bit_array.byte_size(buffer)
  case size - body_start >= length {
    True ->
      bit_array.slice(buffer, body_start + length, size - body_start - length)
    False -> Error(Nil)
  }
}

/// Where the first `\r\n\r\n` in `buffer` starts.
fn head_end(buffer: BitArray, from: Int) -> Result(Int, Nil) {
  case bit_array.slice(buffer, from, 4) {
    Ok(<<"\r\n\r\n">>) -> Ok(from)
    Ok(_) -> head_end(buffer, from + 1)
    Error(Nil) -> Error(Nil)
  }
}

fn close(socket: Socket, server: Subject(Message)) -> Nil {
  let _ = loopback.close(socket)
  process.send(server, Closed)
}

@external(erlang, "erlang", "ports")
fn ports() -> List(Port)

@external(erlang, "erlang", "port_info")
fn port_info(port: Port, item: atom.Atom) -> Dynamic

@external(erlang, "inet", "peername")
fn peername(socket: Port) -> Dynamic
