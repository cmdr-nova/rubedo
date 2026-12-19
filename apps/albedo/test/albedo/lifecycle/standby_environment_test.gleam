//// A standby VM was started by the launcher scripts from the CLI's
//// environment then (`launched`), which they changed into `current`. When a
//// later launch hands over to it with the CLI's environment now (`given`),
//// the daemon must run with what the scripts would have made of `given`.
//// The scripts are modelled per variable: they leave it, prepend to it, add
//// it, remove it, or replace it. A change the standby cannot carry over to
//// `given` refuses the handover, naming the variable, and the CLI boots
//// cold; `ERL_` variables configure the VM itself and must be unchanged.

import albedo/lifecycle/standby
import albedo_property
import gleam/dict.{type Dict}
import gleam/dynamic
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck

type Script {
  Leave
  Prepend(String)
  Add(String)
  Remove
  Replace(String)
}

type Variable {
  Variable(
    name: String,
    launched: Option(String),
    script: Script,
    given: Option(String),
  )
}

const names = [
  "PATH", "HOME", "LANG", "ERL_FLAGS", "ALBEDO_STANDBY_ENV", "BINDIR",
]

fn value() -> qcheck.Generator(String) {
  qcheck.from_generators(qcheck.return("a"), [
    qcheck.return("b"),
    qcheck.return("x:a"),
  ])
}

fn variable(name: String) -> qcheck.Generator(Variable) {
  use launched <- qcheck.bind(qcheck.option_from(value()))
  let script = case launched {
    // The scripts can only add a variable the CLI did not set.
    None ->
      qcheck.from_generators(qcheck.return(Leave), [
        qcheck.map(value(), Add),
      ])
    Some(_) ->
      qcheck.from_generators(qcheck.return(Leave), [
        qcheck.map(
          qcheck.from_generators(qcheck.return("p:"), [qcheck.return("q:")]),
          Prepend,
        ),
        qcheck.return(Remove),
        // Never a value ending in what it replaced, which reads as a prefix.
        qcheck.return(Replace("Z")),
      ])
  }
  use script <- qcheck.bind(script)
  // Now the CLI's value is often the same as then, sometimes another one,
  // unset, or newly set.
  let given =
    qcheck.from_weighted_generators(#(2, qcheck.return(launched)), [
      #(1, qcheck.option_from(value())),
    ])
  qcheck.map(given, fn(given) { Variable(name, launched, script, given) })
}

fn variables() -> qcheck.Generator(List(Variable)) {
  list.fold(list.reverse(names), qcheck.return([]), fn(rest, name) {
    qcheck.map2(variable(name), rest, fn(one, rest) { [one, ..rest] })
  })
}

/// What the scripts made of a variable whose value was `value`.
fn run(script: Script, value: Option(String)) -> Option(String) {
  case script, value {
    Leave, _ -> value
    Prepend(prefix), Some(value) -> Some(prefix <> value)
    Add(added), None -> Some(added)
    Remove, _ -> None
    Replace(replacement), Some(_) -> Some(replacement)
    _, _ -> value
  }
}

/// The variable a cold launch with `given` would have, or `Error` when the
/// standby cannot know it.
fn expected(variable: Variable) -> Result(Option(String), Nil) {
  let Variable(name:, launched:, script:, given:) = variable
  let current = run(script, launched)
  case name {
    "ALBEDO_STANDBY_" <> _ -> Ok(None)
    "BINDIR" -> Ok(current)
    "ERL_" <> _ ->
      case given == launched {
        True -> Ok(current)
        False -> Error(Nil)
      }
    _ -> expected_script(script, launched, given, current)
  }
}

fn expected_script(
  script: Script,
  launched: Option(String),
  given: Option(String),
  current: Option(String),
) -> Result(Option(String), Nil) {
  case script, given {
    Leave, _ | Remove, _ -> Ok(run(script, given))
    // A prepend carries over to any value now, but an unset one may mean the
    // scripts' default, which the standby does not know.
    Prepend(_), Some(_) -> Ok(run(script, given))
    Add(_), None -> Ok(current)
    Replace(_), _ if given == launched -> Ok(current)
    _, _ -> Error(Nil)
  }
}

fn environment(
  variables: List(Variable),
  pick: fn(Variable) -> Option(String),
) -> Dict(String, String) {
  list.filter_map(variables, fn(variable) {
    pick(variable)
    |> option.map(fn(value) { #(variable.name, value) })
    |> option.to_result(Nil)
  })
  |> dict.from_list
}

pub fn a_handover_runs_what_a_cold_launch_would_or_refuses_test() -> Nil {
  albedo_property.run(2000, variables(), fn(variables) {
    let given = environment(variables, fn(one) { one.given })
    let launched = environment(variables, fn(one) { one.launched })
    let current =
      environment(variables, fn(one) { run(one.script, one.launched) })
    let sorted =
      list.sort(variables, fn(a, b) { string.compare(a.name, b.name) })
    let want = case list.find(sorted, fn(one) { expected(one) == Error(Nil) }) {
      Ok(refused) -> Error("environment differs: " <> refused.name)
      Error(Nil) ->
        Ok(
          list.filter_map(sorted, fn(one) {
            let assert Ok(value) = expected(one)
            option.map(value, fn(value) { #(one.name, value) })
            |> option.to_result(Nil)
          }),
        )
    }
    assert standby.merge(given, current, launched) == want
      as string.inspect(variables)
  })
}

/// The bootstrap saved the launcher's `BINDIR` for the daemon's children when
/// the standby started; after a handover they get the one the CLI has now, and
/// none once the CLI has none.
pub fn a_handover_saves_the_clis_launch_variables_for_children_test() -> Nil {
  let launched = dict.from_list([#("BINDIR", "/old")])
  let current =
    dict.from_list([
      #("ALBEDO_CALLER_ENV", "1"),
      #("ALBEDO_CALLER_BINDIR", "/old"),
      #("BINDIR", "/otp/bin"),
    ])
  let assert Ok(merged) =
    standby.merge(dict.from_list([#("BINDIR", "/new")]), current, launched)
  assert list.contains(merged, #("ALBEDO_CALLER_BINDIR", "/new"))
  assert list.contains(merged, #("ALBEDO_CALLER_ENV", "1"))
  assert list.contains(merged, #("BINDIR", "/otp/bin"))
  let assert Ok(merged) = standby.merge(dict.new(), current, launched)
  assert !list.any(merged, fn(pair) { pair.0 == "ALBEDO_CALLER_BINDIR" })
}

/// A standby serves only the build it was started from: a handover asking
/// for any other digest is refused as another build before its environment
/// is read, even one that shares the 16-character prefix the CLI files
/// standby records under. Its own digest is never refused as another build.
pub fn a_standby_refuses_any_other_build_test() -> Nil {
  let own = "0123456789abcdef" <> string.repeat("a", 48)
  let digest =
    qcheck.from_generators(qcheck.return(own), [
      qcheck.return("0123456789abcdef" <> string.repeat("b", 48)),
      qcheck.return(string.drop_end(own, 1)),
      qcheck.return(own <> "0"),
      qcheck.return(string.uppercase(own)),
      qcheck.return(""),
    ])
  albedo_property.run(50, digest, fn(asked) {
    let request =
      dynamic.properties([
        #(dynamic.string("digest"), dynamic.string(asked)),
        #(dynamic.string("max_fds"), dynamic.int(-1)),
        #(dynamic.string("env"), dynamic.properties([])),
        #(dynamic.string("cwd"), dynamic.string("/")),
      ])
    let answer = standby.environment(request, own, [], dynamic.properties([]))
    assert { answer == Error("build differs") } == { asked != own } as asked
  })
}
