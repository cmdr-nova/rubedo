/// A slow first start and a bounded restart are timing races E2E cannot
/// set up on demand.
import albedo/http/listener
import albedo_clock
import albedo_property
import gleam/bit_array
import gleam/bytes_tree
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/http/request
import gleam/http/response
import gleam/list
import gleam/otp/actor
import gleam/otp/static_supervisor
import gleam/result
import gleam/string
import gleeunit/should
import mist

pub fn a_start_that_outlives_its_wait_never_comes_up_test() -> Nil {
  // The start never finishes, so the wait cannot lose a race with it on a
  // starved scheduler. Once the wait gives up, the keeper running the start
  // is gone, and a tree it would have started cannot come up later.
  let keepers = process.new_subject()
  listener.keep(
    0,
    fn() {
      process.send(keepers, process.self())
      process.sleep_forever()
      static_supervisor.new(static_supervisor.OneForOne)
      |> static_supervisor.start
    },
    50,
    listener.Always,
  )
  |> should.equal(Error(listener.TimedOut))
  case process.receive(keepers, 0) {
    Ok(keeper) -> process.is_alive(keeper) |> should.be_false
    // Killed before it ran the start at all.
    Error(Nil) -> Nil
  }
}

pub fn a_bounded_listener_stops_after_its_failed_restarts_test() -> Nil {
  let calls = process.new_subject()
  let stopped = process.new_subject()
  // What the first call runs is started and loaded here, before the keeper's
  // wait begins: under CI load, loading the tree's code inside that call
  // outlasted the wait on its own.
  let assert Ok(tree) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.start
  process.unlink(tree.pid)
  let _ = count("listener_test_calls")
  let _ = albedo_clock.monotonic_ms()
  let start = fn() {
    // The start runs in the keeper, so its process dictionary counts calls.
    let call = count("listener_test_calls")
    process.send(calls, #(call, albedo_clock.monotonic_ms()))
    case call {
      1 -> {
        process.link(tree.pid)
        Ok(tree)
      }
      _ -> Error(actor.InitFailed("port taken"))
    }
  }
  listener.keep(
    0,
    start,
    1000,
    listener.Bounded(2, fn() { process.send(stopped, Nil) }),
  )
  |> should.equal(Ok(Nil))
  let killed = albedo_clock.monotonic_ms()
  // The keeper prints each restart and the give-up to stderr, the three
  // `listener ...` lines every gate log shows; "port taken" is this start's.
  process.kill(tree.pid)
  // The keeper pauses 750 ms in all; the wait leaves a loaded host room, and
  // a miss says when each start ran.
  let gave_up = process.receive(stopped, 20_000)
  let starts = drain(calls, [])
  case gave_up {
    Ok(Nil) -> Nil
    Error(Nil) ->
      panic as {
        "no give-up 20 s after the kill; starts at ms after it: "
        <> string.inspect(list.map(starts, fn(start) { start.1 - killed }))
      }
  }
  list.map(starts, fn(start) { start.0 }) |> should.equal([1, 2, 3])
}

fn drain(
  calls: process.Subject(#(Int, Int)),
  seen: List(#(Int, Int)),
) -> List(#(Int, Int)) {
  case process.receive(calls, 0) {
    Ok(call) -> drain(calls, [call, ..seen])
    Error(Nil) -> list.reverse(seen)
  }
}

fn count(key: String) -> Int {
  let call = case decode.run(get(key), decode.int) {
    Ok(previous) -> previous + 1
    Error(_) -> 1
  }
  put(key, call)
  call
}

@external(erlang, "erlang", "get")
fn get(key: String) -> Dynamic

@external(erlang, "erlang", "put")
fn put(key: String, value: Int) -> Dynamic

// ---- a real mist listener ----------------------------------------------------

type Socket

@external(erlang, "gen_tcp", "listen")
fn tcp_listen(port: Int, options: List(Dynamic)) -> Result(Socket, Dynamic)

@external(erlang, "inet", "port")
fn socket_port(socket: Socket) -> Result(Int, Dynamic)

@external(erlang, "gen_tcp", "close")
fn tcp_close(socket: Socket) -> Dynamic

@external(erlang, "gen_tcp", "connect")
fn tcp_connect(
  address: #(Int, Int, Int, Int),
  port: Int,
  options: List(Dynamic),
  timeout: Int,
) -> Result(Socket, Dynamic)

@external(erlang, "gen_tcp", "send")
fn tcp_send(socket: Socket, data: BitArray) -> Dynamic

@external(erlang, "gen_tcp", "recv")
fn tcp_recv(
  socket: Socket,
  length: Int,
  timeout: Int,
) -> Result(BitArray, Dynamic)

fn options() -> List(Dynamic) {
  [
    atom.to_dynamic(atom.create("binary")),
    to_dynamic(#(atom.create("active"), False)),
  ]
}

@external(erlang, "gleam_stdlib", "identity")
fn to_dynamic(value: a) -> Dynamic

/// A port nothing listens on now.
fn free_port() -> Int {
  let assert Ok(socket) = tcp_listen(0, options())
  let assert Ok(port) = socket_port(socket)
  let _ = tcp_close(socket)
  port
}

fn hello(
  _: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  response.new(200)
  |> response.set_body(mist.Bytes(bytes_tree.from_string("hello")))
}

fn connect(port: Int) -> Result(Socket, Dynamic) {
  tcp_connect(#(127, 0, 0, 1), port, options(), 1000)
}

/// A whole response to one request on a fresh connection.
fn request_once(port: Int) -> Result(BitArray, Dynamic) {
  use socket <- result.try(connect(port))
  let _ = tcp_send(socket, <<"GET / HTTP/1.1\r\nhost: x\r\n\r\n":utf8>>)
  let answer = tcp_recv(socket, 0, 5000)
  let _ = tcp_close(socket)
  answer
}

/// A connection that sends nothing, or nothing more after a response, is
/// closed once mist's idle time passes, so idle clients cannot pin file
/// descriptors (vendor/mist/ALBEDO.md). The daemon keeps mist's 10 s; this
/// listener closes after 200 ms.
pub fn an_idle_connection_is_closed_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let port = free_port()
  let assert Ok(started) =
    mist.new(hello)
    |> mist.bind("127.0.0.1")
    |> mist.port(port)
    |> mist.idle_timeout(200)
    |> mist.after_start(fn(_, _, _) { Nil })
    |> mist.start
  process.unlink(started.pid)
  // Never a request.
  let assert Ok(silent) = connect(port)
  let began = albedo_clock.monotonic_ms()
  assert tcp_recv(silent, 0, 10_000)
    == Error(atom.to_dynamic(atom.create("closed")))
  let waited = albedo_clock.monotonic_ms() - began
  assert waited >= 150 && waited < 5000
  // A kept-alive connection after its response.
  let assert Ok(kept) = connect(port)
  let _ = tcp_send(kept, <<"GET / HTTP/1.1\r\nhost: x\r\n\r\n":utf8>>)
  let assert Ok(answer) = tcp_recv(kept, 0, 5000)
  assert string.starts_with(bit_string(answer), "HTTP/1.1 200")
  assert tcp_recv(kept, 0, 10_000)
    == Error(atom.to_dynamic(atom.create("closed")))
  process.kill(started.pid)
}

/// A listener tree that gives up must come back on the port it had: a port
/// the OS picked at each start would leave daemon.json naming one no client
/// can reach. The keeper restarts a real mist tree killed under it.
pub fn a_killed_listener_comes_back_on_its_port_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let port = free_port()
  let trees = process.new_subject()
  let assert Ok(Nil) =
    listener.keep(
      port,
      fn() {
        let started =
          mist.new(hello)
          |> mist.bind("127.0.0.1")
          |> mist.port(port)
          |> mist.after_start(fn(_, _, _) { Nil })
          |> mist.start
        case started {
          Ok(tree) -> process.send(trees, tree.pid)
          Error(_) -> Nil
        }
        started
      },
      10_000,
      listener.Always,
    )
  let assert Ok(first) = process.receive(trees, 1000)
  let assert Ok(_) = request_once(port)
  process.kill(first)
  let assert Ok(second) = process.receive(trees, 10_000)
    as "the keeper never restarted the listener"
  assert second != first
  let assert Ok(answer) = request_once(port)
  assert string.starts_with(bit_string(answer), "HTTP/1.1 200")
}

fn bit_string(bits: BitArray) -> String {
  bit_array.to_string(bits) |> result.unwrap("")
}
