//// Exercise the same state machine the owned observer runs without sleeping.

import albedo_ext_warm/idle
import gleam/erlang/process
import gleam/option.{None, Some}

pub fn only_one_live_timer_can_spend_the_latest_prefix_test() -> Nil {
  let timers = process.new_subject()
  let attempts = process.new_subject()
  let prefix =
    idle.Prefix(
      "profile",
      "url",
      "model",
      [3600, 300],
      100_000,
      500,
      1000,
      process.send(attempts, _),
    )
  let env =
    idle.Env(
      now: fn() { 1000 },
      minimum: fn() { Some(100_000) },
      policy: fn(_) { None },
      arm: fn(delay, message) {
        process.send(timers, #(delay, message))
        fn() { Nil }
      },
    )
  let arm = fn(state) {
    let state = idle.step(env, state, idle.Sent(prefix))
    let state = idle.step(env, state, idle.Ended)
    let assert Ok(#(255_000, tick)) = process.receive(timers, 0)
    #(state, tick)
  }
  let #(state, old) = arm(idle.new())
  let #(state, tick) = arm(idle.step(env, state, idle.Invalidate))
  let due = idle.Env(..env, now: fn() { 256_000 })
  let state = idle.step(due, state, old)
  assert process.receive(attempts, 0) == Error(Nil)
  let state = idle.step(due, state, tick)
  let state = idle.step(due, state, tick)
  assert process.receive(attempts, 0) == Ok(270_999)
  let #(state, late) = arm(state)
  let _ = idle.step(idle.Env(..due, now: fn() { 271_000 }), state, late)
  assert process.receive(attempts, 0) == Error(Nil)
}

pub fn unknown_clock_small_prefix_or_failed_turn_never_arm_test() -> Nil {
  let env =
    idle.Env(fn() { 1000 }, fn() { Some(100_000) }, fn(_) { None }, fn(_, _) {
      panic as "timer should not arm"
    })
  let prefix =
    idle.Prefix("profile", "url", "model", [300], 100_000, 500, 1000, fn(_) {
      Nil
    })
  let state =
    idle.step(env, idle.new(), idle.Sent(idle.Prefix(..prefix, marks: [])))
  let state = idle.step(env, state, idle.Ended)
  let state =
    idle.step(env, state, idle.Sent(idle.Prefix(..prefix, cached: 99_999)))
  let state = idle.step(env, state, idle.Ended)
  let state = idle.step(env, state, idle.Sent(prefix))
  let state = idle.step(env, state, idle.Invalidate)
  let _ = idle.step(env, state, idle.Ended)
  Nil
}
