//// A turn that ends without a provider call of its own (its call failed)
//// leaves the session waiting on the same prefix. The next ping is due an
//// interval after the latest send of that prefix, which may be a ping, not
//// an interval after the turn call the warmer first kept.

import albedo_ext_warm/extension as warm
import albedo_model as types
import albedo_sdk/compaction
import albedo_sdk/extension
import albedo_sdk/request_history
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}

@external(erlang, "atomics", "new")
fn atomics(arity: Int, options: List(Nil)) -> Cells

@external(erlang, "atomics", "put")
fn put(cells: Cells, index: Int, value: Int) -> Nil

@external(erlang, "atomics", "get")
fn get(cells: Cells, index: Int) -> Int

type Cells

pub fn a_turn_without_a_call_waits_an_interval_from_the_last_ping_test() -> Nil {
  let clock = atomics(1, [])
  put(clock, 1, 1_000_000)
  let timers = process.new_subject()
  let pings = process.new_subject()
  let env = timer_env(clock, timers)
  let usage = types.Usage(4000, 10, Some(2000), None, None, None, None)
  let handle =
    extension.Session(
      id: "session",
      call: fn(_, _) {
        process.send(pings, get(clock, 1))
        Ok(compaction.Answer(Some(usage), Error("")))
      },
      refresh: fn(_) { Nil },
      compact_if_idle: fn(_) { Nil },
      awaited: fn() { True },
    )
  let call =
    extension.SentCall(
      request: types.Request(
        "model",
        None,
        [types.User("hello")],
        [],
        Some(4096),
        types.defaults,
      ),
      prefix: request_history.Prefix("head", 1, None, None, None),
      usage: Some(usage),
      marks: [],
      profile: "warm",
      endpoint: "https://example.invalid",
      protocol: types.Responses,
      started_ms: 1_000_000,
      finished_ms: 1_000_000,
    )
  let observe = fn(warmer, event) {
    warm.step(env, warmer, warm.Observed(handle, event))
  }
  // Fires every timer due by now, oldest first.
  let fire = fn(warmer) {
    let due = drain(timers, [])
    list.fold(due, warmer, fn(warmer, timer) {
      let #(at, message) = timer
      case at <= get(clock, 1) {
        True -> warm.step(env, warmer, message)
        False -> {
          process.send(timers, timer)
          warmer
        }
      }
    })
  }
  let warmer =
    warm.new()
    |> observe(extension.Stirred)
    |> observe(extension.CallSent(call))
    |> observe(extension.TurnEnded(False))
  put(clock, 1, 1_009_000)
  let warmer = fire(warmer)
  assert drain(pings, []) == [1_009_000]
  // A turn whose provider call failed ends half a second later.
  put(clock, 1, 1_009_500)
  let warmer =
    warmer
    |> observe(extension.Stirred)
    |> observe(extension.TurnEnded(False))
    |> fire
  assert drain(pings, []) == []
  put(clock, 1, 1_018_000)
  let _ = fire(warmer)
  assert drain(pings, []) == [1_018_000]
}

fn timer_env(
  clock: Cells,
  timers: process.Subject(#(Int, warm.Message)),
) -> warm.Env {
  warm.Env(
    now: fn() { get(clock, 1) },
    after: fn(delay, message) {
      process.send(timers, #(get(clock, 1) + delay, message))
    },
    plan: fn(_) { Some(warm.Plan(10_000, 9000, 3, False)) },
  )
}

fn drain(subject: process.Subject(a), acc: List(a)) -> List(a) {
  case process.receive(subject, 0) {
    Ok(item) -> drain(subject, [item, ..acc])
    Error(Nil) -> list.reverse(acc)
  }
}
