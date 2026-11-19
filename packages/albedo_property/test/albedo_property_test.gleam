//// A wrong mapping would make the gate random, ignore a reproduction seed, or
//// hide which seed failed.

import albedo_property.{Budget}
import albedo_protect
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/option.{None, Some}
import gleam/string
import gleeunit
import qcheck

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn the_variables_choose_the_seed_and_budget_test() -> Nil {
  assert albedo_property.budget(None, None, 50)
    == Ok(Budget(seed: albedo_property.gate_seed, cases: 50))
  assert albedo_property.budget(Some("42"), Some("9000"), 50)
    == Ok(Budget(seed: 42, cases: 9000))
  let assert Ok(Budget(cases: 50, ..)) =
    albedo_property.budget(Some("random"), None, 50)
  assert albedo_property.budget(Some("seed"), None, 50) == Error(Nil)
  assert albedo_property.budget(None, Some("0"), 50) == Error(Nil)
}

pub fn a_failure_still_fails_with_the_seed_and_shrunk_value_test() -> Nil {
  let assert Error(crash) =
    albedo_protect.rescue(fn() {
      albedo_property.run(100, qcheck.bounded_int(0, 1000), fn(n) {
        assert n < 10
      })
    })
  let assert Ok(report) =
    decode.run(crash.reason, decode.at([atom.create("message")], decode.string))
  assert string.starts_with(
    report,
    "property failed with ALBEDO_PROPERTY_SEED=1 ALBEDO_PROPERTY_CASES=100\n",
  )
  // qcheck shrinks the counterexample to the boundary.
  assert string.contains(report, "10")
}
