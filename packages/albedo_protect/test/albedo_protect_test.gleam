//// A caller relies on three promises: a crash comes back as a value, a
//// rescued crash raises again unchanged, and `finally` runs its cleanup
//// without swallowing the exception. Each is checked against a real raise.

import albedo_protect
import gleam/erlang/atom
import gleam/erlang/process
import gleam/string
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn a_value_passes_through_test() -> Nil {
  let assert Ok(5) = albedo_protect.attempt(fn() { 5 })
  let assert Ok(5) = albedo_protect.guarded(fn() { Ok(5) })
  let assert Error("refused") =
    albedo_protect.guarded(fn() { Error("refused") })
  Nil
}

pub fn a_crash_is_an_error_with_its_class_and_reason_test() -> Nil {
  let assert Error(text) = albedo_protect.attempt(fn() { panic as "boom" })
  let assert True = string.starts_with(text, "error: ")
  let assert True = string.contains(text, "boom")
  let assert Error("crashed, " <> _) =
    albedo_protect.guarded(fn() { panic as "boom" })
  Nil
}

pub fn a_rescued_crash_raises_again_unchanged_test() -> Nil {
  let assert Error(crash) = albedo_protect.rescue(fn() { panic as "first" })
  let assert True = crash.class == atom.create("error")
  let assert Error(again) =
    albedo_protect.rescue(fn() { albedo_protect.raise(crash) })
  let assert True = again == crash
  Nil
}

pub fn finally_runs_after_a_return_and_after_a_crash_test() -> Nil {
  let ran = process.new_subject()
  let assert 7 =
    albedo_protect.finally(run: fn() { 7 }, after: fn() {
      process.send(ran, Nil)
    })
  let assert Ok(Nil) = process.receive(ran, 0)
  let assert Error(crash) =
    albedo_protect.rescue(fn() {
      albedo_protect.finally(run: fn() { panic as "kept" }, after: fn() {
        process.send(ran, Nil)
      })
    })
  let assert Ok(Nil) = process.receive(ran, 0)
  let assert True =
    string.contains(albedo_protect.describe(crash.reason), "kept")
  Nil
}
