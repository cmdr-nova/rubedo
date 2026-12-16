//// A unix socket hands its owner one event per `ready`, joins nothing itself,
//// and reports a peer's close and a path nothing listens on.

import albedo_ports/unix_socket.{type Socket}
import gleam/bit_array
import gleam/bytes_tree
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/string

const wait_ms = 2000

/// The buffer the tests connect with: a line longer than it arrives in parts.
const line_bytes = 16

/// Lines of the lengths around the buffer, its multiples included, are read
/// back whole from their parts, and only a part that ends its line is
/// complete.
pub fn lines_are_read_back_whole_from_their_parts_test() -> Nil {
  let lines =
    [0, 1, 15, 16, 17, 31, 32, 33, 64, 3, 0]
    |> list.map(string.repeat("x", _))
  use socket <- connected(fn(peer) {
    list.each(lines, fn(line) { peer_send(peer, <<line:utf8, "\n":utf8>>) })
  })
  assert read_lines(socket, list.length(lines), <<>>, []) == lines
}

/// A peer that writes ahead of its reader waits in the socket: nothing
/// arrives before `ready`, and one event arrives for each.
pub fn a_socket_hands_over_one_event_per_ready_test() -> Nil {
  use socket <- connected(fn(peer) { peer_send(peer, <<"one\ntwo\n":utf8>>) })
  assert next(socket, 100) == Error(Nil)
  unix_socket.ready(socket)
  assert next(socket, wait_ms) == Ok(unix_socket.Line(<<"one":utf8>>, True))
  assert next(socket, 100) == Error(Nil)
  unix_socket.ready(socket)
  assert next(socket, wait_ms) == Ok(unix_socket.Line(<<"two":utf8>>, True))
}

/// What the peer wrote before it closed is still read, and then the close.
pub fn a_peer_that_closes_is_reported_after_what_it_wrote_test() -> Nil {
  let closed = process.new_subject()
  use socket <- connected_reporting_close(
    fn(peer) { peer_send(peer, <<"last\n":utf8>>) },
    closed,
  )
  // Wait until the peer has closed its end before the first read asks.
  let assert Ok(Nil) = process.receive(closed, wait_ms)
  unix_socket.ready(socket)
  assert next(socket, wait_ms) == Ok(unix_socket.Line(<<"last":utf8>>, True))
  unix_socket.ready(socket)
  assert next(socket, wait_ms) == Ok(unix_socket.Closed)
  assert unix_socket.send(socket, bytes_tree.from_string("late\n")) != Ok(Nil)
}

pub fn a_path_nothing_listens_on_names_why_test() -> Nil {
  let assert Error(unix_socket.Failed(reason)) =
    unix_socket.connect(socket_path(), line_bytes, wait_ms)
  assert string.contains(reason, "enoent")
}

/// Reads `count` whole lines, joining the parts of each.
fn read_lines(
  socket: Socket,
  count: Int,
  partial: BitArray,
  lines: List(String),
) -> List(String) {
  case count {
    0 -> list.reverse(lines)
    _ -> {
      unix_socket.ready(socket)
      let assert Ok(unix_socket.Line(bytes, complete)) = next(socket, wait_ms)
      // Only a line's last part may be shorter than the buffer.
      assert complete || bit_array.byte_size(bytes) == line_bytes
      let joined = bit_array.append(partial, bytes)
      case complete {
        False -> read_lines(socket, count, joined, lines)
        True -> {
          let assert Ok(line) = bit_array.to_string(joined)
          read_lines(socket, count - 1, <<>>, [line, ..lines])
        }
      }
    }
  }
}

fn next(socket: Socket, timeout_ms: Int) -> Result(unix_socket.Event, Nil) {
  process.new_selector()
  |> unix_socket.select(socket, fn(event) { event })
  |> process.selector_receive(timeout_ms)
}

/// Runs `body` with a socket connected to a peer that runs `script` and then
/// closes its end.
fn connected(script: fn(Peer) -> Nil, body: fn(Socket) -> Nil) -> Nil {
  connected_reporting_close(script, process.new_subject(), body)
}

fn connected_reporting_close(
  script: fn(Peer) -> Nil,
  closed: process.Subject(Nil),
  body: fn(Socket) -> Nil,
) -> Nil {
  let path = socket_path()
  // A run that failed left its file, and unique integers repeat across runs.
  let _ = delete_file(path)
  let assert Ok(listener) =
    listen(0, [
      term(#(atom.create("ifaddr"), #(atom.create("local"), path))),
      atom.to_dynamic(atom.create("binary")),
      term(#(atom.create("active"), False)),
    ])
  let _ =
    process.spawn(fn() {
      let assert Ok(peer) = accept(listener)
      script(peer)
      peer_close(peer)
      process.send(closed, Nil)
    })
  let assert Ok(socket) = unix_socket.connect(path, line_bytes, wait_ms)
  body(socket)
  unix_socket.close(socket)
  peer_close(listener)
  let _ = delete_file(path)
  Nil
}

fn socket_path() -> String {
  "/tmp/albedo-ports-"
  <> int.to_string(unique_integer([atom.create("positive")]))
  <> ".sock"
}

/// The listening socket, or the peer's end of an accepted connection.
type Peer

@external(erlang, "gen_tcp", "listen")
fn listen(port: Int, settings: List(Dynamic)) -> Result(Peer, Dynamic)

@external(erlang, "gen_tcp", "accept")
fn accept(listener: Peer) -> Result(Peer, Dynamic)

fn peer_send(peer: Peer, bytes: BitArray) -> Nil {
  let _ = gen_tcp_send(peer, bytes)
  Nil
}

fn peer_close(peer: Peer) -> Nil {
  let _ = gen_tcp_close(peer)
  Nil
}

@external(erlang, "gen_tcp", "send")
fn gen_tcp_send(peer: Peer, bytes: BitArray) -> Dynamic

@external(erlang, "gen_tcp", "close")
fn gen_tcp_close(peer: Peer) -> Dynamic

@external(erlang, "file", "delete")
fn delete_file(path: String) -> Dynamic

@external(erlang, "erlang", "unique_integer")
fn unique_integer(settings: List(atom.Atom)) -> Int

@external(erlang, "gleam_stdlib", "identity")
fn term(value: a) -> Dynamic
