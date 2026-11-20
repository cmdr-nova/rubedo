//// Which reasoning effort a session's requests ask for
//// (`runtime.decide_effort`), and the level a model gets when it lacks the
//// one asked for (`types.nearest_effort`).
////
//// Defects: an inherited profile effort the model does not list sent
//// anyway; `inherit` without a profile effort not falling back to the
//// catalog default; a legacy null sending an effort (or a Codex one losing
//// the medium it was saved as); an unknown level accepted; the model's
//// levels or the catalog read when the choice does not need them; a nearest
//// level that turns reasoning off or steps the wrong way. The rules are the
//// functions' documentation; the end-to-end cases kept in
//// session_configure_test carry them to the provider wire.

import albedo/runtime
import albedo_model as types
import albedo_property
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import qcheck.{type Generator}

const levels = [
  types.NoReasoning,
  types.Minimal,
  types.Low,
  types.Medium,
  types.High,
  types.XHigh,
  types.Max,
]

fn level_name() -> Generator(String) {
  qcheck.from_generators(qcheck.return("low"), [
    qcheck.return("medium"),
    qcheck.return("high"),
    qcheck.return("none"),
    qcheck.return("max"),
  ])
}

fn saved() -> Generator(Option(String)) {
  qcheck.from_generators(qcheck.return(None), [
    qcheck.return(Some("inherit")),
    qcheck.return(Some("default")),
    qcheck.return(Some("bogus")),
    qcheck.map(level_name(), Some),
  ])
}

fn subset() -> Generator(List(types.Effort)) {
  qcheck.fixed_length_list_from(qcheck.bool(), list.length(levels))
  |> qcheck.map(fn(keep) {
    list.zip(levels, keep)
    |> list.filter_map(fn(pair) {
      case pair.1 {
        True -> Ok(pair.0)
        False -> Error(Nil)
      }
    })
  })
}

type Case {
  Case(
    choice: Option(String),
    configured: Option(String),
    supported: List(types.Effort),
    catalog: Option(types.Effort),
    provider: String,
  )
}

fn case_() -> Generator(Case) {
  use #(choice, configured), #(supported, catalog, provider) <- qcheck.map2(
    qcheck.tuple2(saved(), saved()),
    qcheck.tuple3(
      subset(),
      qcheck.option_from(
        qcheck.from_generators(qcheck.return(types.Low), [
          qcheck.return(types.High),
        ]),
      ),
      qcheck.from_generators(qcheck.return("codex"), [qcheck.return("openai")]),
    ),
  )
  Case(choice, configured, supported, catalog, provider)
}

/// The documented answer, and whether it reads the model's levels and the
/// catalog default.
fn expected(
  case_: Case,
) -> #(Result(Option(types.Effort), runtime.EffortError), Bool, Bool) {
  let parse = fn(name) {
    case types.parse_effort(name) {
      Ok(effort) -> Ok(Some(effort))
      Error(_) -> Error(runtime.EffortUnknown(name))
    }
  }
  let catalog = #(Ok(case_.catalog), False, True)
  case case_.choice {
    None ->
      case case_.provider {
        "codex" -> #(Ok(Some(types.Medium)), False, False)
        _ -> #(Ok(None), False, False)
      }
    Some("default") -> catalog
    Some("inherit") ->
      case case_.configured {
        None | Some("inherit") | Some("default") -> catalog
        Some(level) ->
          case types.parse_effort(level) {
            Ok(effort) ->
              case list.contains(case_.supported, effort) {
                True -> #(Ok(Some(effort)), True, False)
                False -> #(Error(runtime.SavedEffortUnsupported), True, False)
              }
            Error(_) -> #(Error(runtime.SavedEffortUnsupported), False, False)
          }
      }
    Some(level) -> #(parse(level), False, False)
  }
}

pub fn the_effort_follows_the_saved_intent_test() -> Nil {
  use case_ <- albedo_property.run(400, case_())
  let reads = process.new_subject()
  let answer =
    runtime.decide_effort(
      case_.choice,
      case_.configured,
      fn() {
        process.send(reads, "supported")
        case_.supported
      },
      fn() {
        process.send(reads, "catalog")
        case_.catalog
      },
      case_.provider,
    )
  let read = drain(reads, [])
  let #(wanted, reads_supported, reads_catalog) = expected(case_)
  assert answer == wanted
  // An unparsable inherited level is refused without reading the model's
  // levels; any other read happens only when the choice needs it.
  assert !reads_supported || list.contains(read, "supported")
  assert list.contains(read, "catalog") == reads_catalog
}

fn drain(subject: process.Subject(String), acc: List(String)) -> List(String) {
  case process.receive(subject, 0) {
    Ok(value) -> drain(subject, [value, ..acc])
    Error(Nil) -> acc
  }
}

fn rank(effort: types.Effort) -> Int {
  let assert Ok(#(_, index)) =
    list.index_map(levels, fn(level, index) { #(level, index) })
    |> list.find(fn(entry) { entry.0 == effort })
  index
}

/// Every wanted level against every offered set: the wanted level when
/// offered, else the highest offered below it that keeps reasoning on, else
/// the lowest above it, and none only when nothing qualifies.
pub fn the_nearest_effort_is_exhaustively_documented_test() -> Nil {
  let subsets =
    list.fold(levels, [[]], fn(sets, level) {
      list.append(sets, list.map(sets, fn(set) { [level, ..set] }))
    })
  list.each(levels, fn(wanted) {
    list.each(subsets, fn(offered) {
      let below =
        list.filter(offered, fn(level) {
          rank(level) < rank(wanted) && level != types.NoReasoning
        })
      let above = list.filter(offered, fn(level) { rank(level) > rank(wanted) })
      let by_rank = fn(a, b) { int.compare(rank(a), rank(b)) }
      let expected = case list.contains(offered, wanted) {
        True -> Some(wanted)
        False ->
          case
            list.max(below, by_rank),
            list.max(above, fn(a, b) { by_rank(b, a) })
          {
            Ok(level), _ -> Some(level)
            Error(Nil), Ok(level) -> Some(level)
            Error(Nil), Error(Nil) -> None
          }
      }
      assert types.nearest_effort(wanted, offered) == expected
    })
  })
}
