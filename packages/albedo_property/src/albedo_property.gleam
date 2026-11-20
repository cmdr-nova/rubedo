//// qcheck properties under the repository's seed and budget convention
//// (robot-docs/testing.md#seeds-and-budgets).
////
//// `ALBEDO_PROPERTY_SEED` unset runs the gate's fixed seed, `random` a fresh
//// one, and an integer that seed. `ALBEDO_PROPERTY_CASES` replaces each
//// property's gate budget. A failure prints the seed and budget before
//// qcheck's report of the original and shrunk values, so the log alone
//// reproduces it.
////
//// Use it from tests only: add it under `[dev_dependencies]`.

import albedo_env
import albedo_protect
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result
import qcheck

/// The seed every property runs with when `ALBEDO_PROPERTY_SEED` is unset.
pub const gate_seed = 1

/// The seed and case count one property runs with.
pub type Budget {
  Budget(seed: Int, cases: Int)
}

/// Check `property` against `gate_cases` generated values in the gate, or as
/// many as `ALBEDO_PROPERTY_CASES` asks for. It panics with the seed and
/// the shrunk value when a value fails.
pub fn run(
  gate_cases: Int,
  generator: qcheck.Generator(a),
  property: fn(a) -> Nil,
) -> Nil {
  let assert Ok(Budget(seed:, cases:)) =
    budget(
      albedo_env.lookup("ALBEDO_PROPERTY_SEED"),
      albedo_env.lookup("ALBEDO_PROPERTY_CASES"),
      gate_cases,
    )
    as "ALBEDO_PROPERTY_SEED must be unset, \"random\", or an integer, and ALBEDO_PROPERTY_CASES a positive integer"
  let config =
    qcheck.default_config()
    |> qcheck.with_seed(qcheck.seed(seed))
    |> qcheck.with_test_count(cases)
  case albedo_protect.rescue(fn() { qcheck.run(config, generator, property) }) {
    Ok(Nil) -> Nil
    Error(crash) -> {
      // qcheck's report, with the original and shrunk values, is the panic
      // message. Keep it and name the seed in front of it.
      let report =
        decode.run(
          crash.reason,
          decode.at([atom.create("message")], decode.string),
        )
        |> result.lazy_unwrap(fn() { albedo_protect.describe(crash.reason) })
      panic as {
        "property failed with ALBEDO_PROPERTY_SEED="
        <> int.to_string(seed)
        <> " ALBEDO_PROPERTY_CASES="
        <> int.to_string(cases)
        <> "\n"
        <> report
      }
    }
  }
}

/// The budget the two variables ask for. A random seed is drawn here, so the
/// failure report can name it.
pub fn budget(
  seed: Option(String),
  cases: Option(String),
  gate_cases: Int,
) -> Result(Budget, Nil) {
  let seed = case seed {
    None | Some("") -> Ok(gate_seed)
    Some("random") -> Ok(int.random(1_000_000_000))
    Some(text) -> int.parse(text)
  }
  let cases = case cases {
    None | Some("") -> Ok(gate_cases)
    Some(text) -> int.parse(text)
  }
  case seed, cases {
    Ok(seed), Ok(cases) if cases > 0 -> Ok(Budget(seed:, cases:))
    _, _ -> Error(Nil)
  }
}

/// An eunit test with its own time limit, as `within` returns it.
pub type Timed =
  #(atom.Atom, Int, fn() -> Nil)

/// An eunit test with its own time limit, for a test that runs longer than
/// eunit's default. Return it from a function whose name ends in `_test_`:
///
/// ```gleam
/// pub fn a_long_model_test_() -> albedo_property.Timed {
///   albedo_property.within(120, fn() { ... })
/// }
/// ```
pub fn within(seconds: Int, body: fn() -> Nil) -> Timed {
  #(atom.create("timeout"), seconds, body)
}
