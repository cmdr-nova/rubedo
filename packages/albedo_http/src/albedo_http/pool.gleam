//// Kept-alive HTTP/1.1 connections between requests, owned by one process
//// started on first use. A finished exchange may release its connection
//// before the response's last bytes (a chunked terminator) arrive. They are
//// read here, at most `drain_bytes` within `drain_ms`, so the caller never
//// waits, and a request to the same host meanwhile waits for it rather than
//// opening another. An idle connection waits at most `idle_ms`, at most
//// `idle_per_host` per host. One that closes or sends anything meanwhile is
//// dropped.

import albedo_bytes/term
import albedo_clock
import albedo_http/connect.{type Transport}
import albedo_http/framing.{type Framing}
import albedo_http/route.{type Route}
import albedo_http/socket.{type Socket}
import albedo_http/tls.{type Trust}
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Subject, type Timer}
import gleam/erlang/reference.{type Reference}
import gleam/list
import gleam/option.{Some}
import gleam/result

const idle_ms = 60_000

const idle_per_host = 8

const drain_ms = 5000

const drain_bytes = 65_536

// How long a checkout waits for a connection that is still draining before
// opening its own; a new TLS connection costs about as much.
const wait_ms = 50

const call_ms = 1000

/// The transport, host, port, and route a connection reaches, and the roots
/// it verified its server against.
pub type Key =
  #(Transport, String, Int, Route, Trust)

type Message {
  Checkout(reply: Subject(Result(Socket, Nil)), from: Pid, key: Key)
  Checkin(
    key: Key,
    transport: Transport,
    socket: Socket,
    framing: Framing,
    buffer: BitArray,
  )
  Expire(socket: Socket, token: Reference)
  GiveUp(token: Reference)
  SocketData(socket: Socket, bytes: BitArray)
  SocketGone(socket: Socket)
  Other
}

type Conn {
  Conn(
    key: Key,
    transport: Transport,
    phase: Phase,
    since: Int,
    timer: Timer,
    token: Reference,
  )
}

// A draining connection has read `read` body bytes so far.
type Phase {
  Idle
  Draining(framing: Framing, buffer: BitArray, read: Int)
}

// A checkout waiting for a connection to its host that is still draining.
type Waiter {
  Waiter(
    reply: Subject(Result(Socket, Nil)),
    from: Pid,
    token: Reference,
    key: Key,
    timer: Timer,
  )
}

type Pool {
  Pool(self: Subject(Message), selector: process.Selector(Message))
}

/// An idle connection to `key`, now owned by the caller and passive. When
/// the only connections to `key` are still reading the end of a response,
/// waits up to `wait_ms` for one.
pub fn checkout(key: Key) -> Result(Socket, Nil) {
  case process.named(name()) {
    Error(Nil) -> Error(Nil)
    Ok(pool) -> {
      let monitor = process.monitor(pool)
      let reply = process.new_subject()
      process.send(subject(pool), Checkout(reply, process.self(), key))
      let answer =
        process.new_selector()
        |> process.select_map(reply, Ok)
        |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
        |> process.selector_receive(call_ms)
      case answer {
        Ok(Ok(result)) -> {
          process.demonitor_process(monitor)
          result
        }
        Ok(Error(Nil)) -> Error(Nil)
        Error(Nil) -> {
          process.demonitor_process(monitor)
          Error(Nil)
        }
      }
    }
  }
}

/// Gives the pool a passive socket owned by the caller, partway through a
/// response in `framing` with `buffer` not yet framed.
pub fn checkin(
  key: Key,
  transport: Transport,
  socket: Socket,
  framing: Framing,
  buffer: BitArray,
) -> Nil {
  let pool = pool()
  case socket.give(transport, socket, pool) {
    Ok(Nil) ->
      process.send(
        subject(pool),
        Checkin(key, transport, socket, framing, buffer),
      )
    Error(_) -> socket.close(transport, socket)
  }
}

fn pool() -> Pid {
  case process.named(name()) {
    Ok(pid) -> pid
    Error(Nil) -> {
      let pid = process.spawn_unlinked(start)
      case process.register(pid, name()) {
        Ok(Nil) -> pid
        Error(Nil) -> {
          process.kill(pid)
          pool()
        }
      }
    }
  }
}

fn start() -> Nil {
  let self = subject(process.self())
  let selector =
    process.new_selector()
    |> process.select(self)
    |> process.select_record(atom.create("tcp"), 2, data)
    |> process.select_record(atom.create("ssl"), 2, data)
    |> process.select_record(atom.create("tcp_closed"), 1, gone)
    |> process.select_record(atom.create("ssl_closed"), 1, gone)
    |> process.select_record(atom.create("tcp_error"), 2, gone)
    |> process.select_record(atom.create("ssl_error"), 2, gone)
    |> process.select_other(fn(_) { Other })
  loop(Pool(self, selector), dict.new(), [])
}

fn data(message: Dynamic) -> Message {
  SocketData(element(2, message), element(3, message))
}

fn gone(message: Dynamic) -> Message {
  SocketGone(element(2, message))
}

fn loop(pool: Pool, conns: Dict(Socket, Conn), waiters: List(Waiter)) -> Nil {
  case process.selector_receive_forever(pool.selector) {
    Checkout(reply, from, key) -> {
      let token = reference.new()
      let timer = process.send_after(pool.self, wait_ms, GiveUp(token))
      serve(
        pool,
        conns,
        list.append(waiters, [Waiter(reply, from, token, key, timer)]),
      )
    }
    Checkin(key, transport, socket, framing, buffer) -> {
      let token = reference.new()
      let conn =
        Conn(
          key:,
          transport:,
          phase: Draining(framing, <<>>, 0),
          since: 0,
          timer: process.send_after(pool.self, drain_ms, Expire(socket, token)),
          token:,
        )
      let conns = dict.insert(conns, socket, conn)
      serve(pool, settle(pool, socket, conn, buffer, conns), waiters)
    }
    SocketData(socket, bytes) ->
      case dict.get(conns, socket) {
        Ok(Conn(phase: Draining(..), ..) as conn) ->
          serve(pool, settle(pool, socket, conn, bytes, conns), waiters)
        _ -> serve(pool, drop(socket, conns), waiters)
      }
    SocketGone(socket) -> serve(pool, drop(socket, conns), waiters)
    Expire(socket, token) ->
      case dict.get(conns, socket) {
        Ok(conn) if conn.token == token ->
          serve(pool, drop(socket, conns), waiters)
        _ -> loop(pool, conns, waiters)
      }
    GiveUp(token) -> {
      let #(gone, rest) =
        list.partition(waiters, fn(waiter) { waiter.token == token })
      list.each(gone, fn(waiter) { process.send(waiter.reply, Error(Nil)) })
      loop(pool, conns, rest)
    }
    Other -> loop(pool, conns, waiters)
  }
}

// Answers every waiter that can be answered: with an idle connection to its
// host, or none once no connection to its host is draining.
fn serve(pool: Pool, conns: Dict(Socket, Conn), waiters: List(Waiter)) -> Nil {
  let #(conns, waiting) =
    list.fold(waiters, #(conns, []), fn(acc, waiter) {
      let #(conns, kept) = acc
      case idle(waiter.key, conns) == [] && draining(waiter.key, conns) {
        True -> #(conns, [waiter, ..kept])
        False -> {
          process.cancel_timer(waiter.timer)
          let #(reply, rest) = take(waiter.key, waiter.from, conns)
          process.send(waiter.reply, reply)
          #(rest, kept)
        }
      }
    })
  loop(pool, conns, list.reverse(waiting))
}

fn draining(key: Key, conns: Dict(Socket, Conn)) -> Bool {
  dict.values(conns)
  |> list.any(fn(conn) { conn.key == key && conn.phase != Idle })
}

// Reads `bytes` into a draining connection. It turns idle once its response
// ends with nothing after it.
fn settle(
  pool: Pool,
  socket: Socket,
  conn: Conn,
  bytes: BitArray,
  conns: Dict(Socket, Conn),
) -> Dict(Socket, Conn) {
  case conn.phase {
    Idle -> drop(socket, conns)
    Draining(framing, buffer, read) ->
      settle_draining(pool, socket, conn, framing, buffer, read, bytes, conns)
  }
}

fn settle_draining(
  pool: Pool,
  socket: Socket,
  conn: Conn,
  framing: Framing,
  buffer: BitArray,
  read: Int,
  bytes: BitArray,
  conns: Dict(Socket, Conn),
) -> Dict(Socket, Conn) {
  case framing.unframe(framing, bit_array.append(buffer, bytes)) {
    Ok(#(_, framing.Done, <<>>)) -> {
      process.cancel_timer(conn.timer)
      let token = reference.new()
      let idle =
        Conn(
          ..conn,
          phase: Idle,
          since: albedo_clock.monotonic_us(),
          timer: process.send_after(pool.self, idle_ms, Expire(socket, token)),
          token:,
        )
      arm(socket, idle, trim(conn.key, dict.insert(conns, socket, idle)))
    }
    Ok(#(data, next, rest)) if next != framing.Done -> {
      let total =
        list.fold(data, read, fn(total, piece) {
          total + bit_array.byte_size(piece)
        })
      use <- bool.lazy_guard(when: total > drain_bytes, return: fn() {
        drop(socket, conns)
      })
      let draining = Conn(..conn, phase: Draining(next, rest, total))
      arm(socket, draining, dict.insert(conns, socket, draining))
    }
    _ -> drop(socket, conns)
  }
}

fn arm(
  socket: Socket,
  conn: Conn,
  conns: Dict(Socket, Conn),
) -> Dict(Socket, Conn) {
  case socket.active_once(conn.transport, socket) {
    Ok(Nil) -> conns
    Error(_) -> drop(socket, conns)
  }
}

// Keeps the newest `idle_per_host` idle connections to `key`.
fn trim(key: Key, conns: Dict(Socket, Conn)) -> Dict(Socket, Conn) {
  idle(key, conns)
  |> list.drop(idle_per_host)
  |> list.fold(conns, fn(conns, socket) { drop(socket, conns) })
}

// Idle sockets to `key`, newest first.
fn idle(key: Key, conns: Dict(Socket, Conn)) -> List(Socket) {
  dict.to_list(conns)
  |> list.filter_map(fn(entry) {
    let #(socket, conn) = entry
    case conn.key == key && conn.phase == Idle {
      True -> Ok(#(conn.since, socket))
      False -> Error(Nil)
    }
  })
  |> term.sort
  |> list.reverse
  |> list.map(fn(entry) { entry.1 })
}

fn take(
  key: Key,
  from: Pid,
  conns: Dict(Socket, Conn),
) -> #(Result(Socket, Nil), Dict(Socket, Conn)) {
  let newest = case idle(key, conns) {
    [socket, ..] ->
      dict.get(conns, socket) |> result.map(fn(conn) { #(socket, conn) })
    [] -> Error(Nil)
  }
  case newest {
    Error(Nil) -> #(Error(Nil), conns)
    Ok(#(socket, conn)) -> {
      let rest = dict.delete(conns, socket)
      process.cancel_timer(conn.timer)
      let handed =
        socket.passive(conn.transport, socket) == Ok(Nil)
        && !stirred(conn.transport, socket)
        && socket.give(conn.transport, socket, from) == Ok(Nil)
      case handed {
        True -> #(Ok(socket), rest)
        False -> {
          socket.close(conn.transport, socket)
          take(key, from, rest)
        }
      }
    }
  }
}

// Whether an idle socket closed or sent something before it went passive.
fn stirred(transport: Transport, socket: Socket) -> Bool {
  case socket.await(transport, socket, Some(0)) {
    socket.Timeout -> False
    socket.Passive -> stirred(transport, socket)
    socket.Bytes(_) | socket.Closed | socket.SocketError(_) -> True
  }
}

fn drop(socket: Socket, conns: Dict(Socket, Conn)) -> Dict(Socket, Conn) {
  case dict.get(conns, socket) {
    Ok(conn) -> {
      process.cancel_timer(conn.timer)
      socket.close(conn.transport, socket)
      dict.delete(conns, socket)
    }
    Error(Nil) -> conns
  }
}

fn name() -> process.Name(Message) {
  coerce(atom.create("albedo_http_pool"))
}

// The pool's messages carry its registered name as their tag, so a sender
// that found the pool by name still reaches that same process.
fn subject(pool: Pid) -> Subject(Message) {
  process.unsafely_create_subject(pool, coerce(name()))
}

@external(erlang, "erlang", "element")
fn element(index: Int, tuple: Dynamic) -> a

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b
