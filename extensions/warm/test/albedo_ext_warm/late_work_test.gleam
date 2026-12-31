//// A job the turn started reports its start once its process has spawned,
//// which can be after the cell's result ended the turn. The session then
//// reads as waiting on nothing when the turn ends and as waiting on the job
//// by the time a ping is due, and the job's cache must still be warmed.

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

pub fn work_reported_after_the_turn_ends_is_still_warmed_test() -> Nil {
  // Cell 1 is the clock, 2 whether work is awaited (1 or 0).
  let cells = atomics(2, [])
  put(cells, 1, 1_000_000)
  let timers = process.new_subject()
  let pings = process.new_subject()
  let env =
    warm.Env(now: fn() { get(cells, 1) }, plan: fn(_) {
      Some(warm.Plan(10_000, 9000, 3, False, False))
    })
  let usage = types.Usage(4000, 10, Some(2000), None, None, None, None)
  let handle =
    extension.Session(
      id: "session",
      call: fn(_, _) {
        process.send(pings, get(cells, 1))
        Ok(compaction.Answer(Some(usage), Error("")))
      },
      refresh: fn(_) { Nil },
      after_idle: fn(req) { process.send(timers, #(req.at_ms, req)) },
      awaited: fn() { get(cells, 2) == 1 },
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
  let warmer =
    warm.new()
    |> observe(extension.Stirred)
    |> observe(extension.CallSent(call))
    |> observe(extension.TurnEnded(False))
  // The job's start lands after the turn ended.
  put(cells, 2, 1)
  put(cells, 1, 1_009_000)
  let _ =
    list.fold(drain(timers, []), warmer, fn(warmer, timer) {
      let #(at, message) = timer
      assert at <= get(cells, 1)
      {
        let assert extension.Notify(tag) = message.action
        warm.step(
          env,
          warmer,
          warm.Observed(handle, extension.IdleDue(tag, message.latest_ms)),
        )
      }
    })
  assert drain(pings, []) == [1_009_000]
}

fn drain(subject: process.Subject(a), acc: List(a)) -> List(a) {
  case process.receive(subject, 0) {
    Ok(item) -> drain(subject, [item, ..acc])
    Error(Nil) -> list.reverse(acc)
  }
}
