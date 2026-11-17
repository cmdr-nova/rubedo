/// A slow first start and a bounded restart are timing races E2E cannot
/// set up on demand.
import albedo/daemon/listener
import albedo_clock
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/list
import gleam/otp/actor
import gleam/otp/static_supervisor
import gleam/string
import gleeunit/should

pub fn a_start_that_outlives_its_wait_never_comes_up_test() -> Nil {
  let started = process.new_subject()
  listener.keep(
    0,
    fn() {
      process.sleep(200)
      process.send(started, Nil)
      static_supervisor.new(static_supervisor.OneForOne)
      |> static_supervisor.start
    },
    50,
    listener.Always,
  )
  |> should.equal(Error(listener.TimedOut))
  process.receive(started, 400) |> should.equal(Error(Nil))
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
  // The keeper pauses 750 ms in all; a miss says when each start ran.
  let gave_up = process.receive(stopped, 3000)
  let starts = drain(calls, [])
  case gave_up {
    Ok(Nil) -> Nil
    Error(Nil) ->
      panic as {
        "no give-up 3 s after the kill; starts at ms after it: "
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
