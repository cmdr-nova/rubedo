//// Notices a model repeating itself: consecutive steps of a turn that call
//// the same kernel bindings with nearly the same cell code. Each step only
//// compares with the one before it, so a turn keeps one step and a count.
//// See robot-docs/sessions.md, "Repeating steps".

import albedo/harness/sdk/settings
import albedo/text_scalars
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

pub type Settings {
  Settings(steps: settings.Limit, similarity: Int)
}

/// A python cell one step ran: its code and the bindings its trace says it
/// called.
pub type Cell {
  Cell(code: String, calls: List(String))
}

/// A run of `steps` repeating steps, all calling `calls`.
pub type Repeated {
  Repeated(steps: Int, calls: List(String))
}

pub opaque type Watch {
  Watch(settings: Option(Settings), last: Option(Step), streak: Int)
}

type Step {
  Step(calls: List(String), code: String)
}

/// A turn's watch before its first step; it reads the settings at that step.
pub fn new() -> Watch {
  Watch(None, None, 0)
}

/// Bindings that only wait for or read back earlier work: a step that calls
/// nothing else is waiting, not repeating, and ends a run.
const waiting = [
  "agents.self.children", "agents.self.siblings", "cells.info", "cells.list",
  "cells.read", "cells.trace", "mail.open", "output.list", "output.read",
]

/// How much of a step's code is compared, which bounds the comparison to
/// about 20 ms.
const compared = 8192

/// The watch after a step that ran `cells`, and the run it completed, if
/// any. Once a run is reported the count starts again, so a model that goes
/// on repeating hears about it once per `steps` steps.
pub fn step(watch: Watch, cells: List(Cell)) -> #(Watch, Option(Repeated)) {
  let found = option.lazy_unwrap(watch.settings, load)
  let reset = Watch(Some(found), None, 0)
  case found.steps, signature(cells) {
    settings.Unlimited, _ | _, None -> #(reset, None)
    settings.Limited(steps), Some(step) -> {
      let streak = case watch.last {
        Some(last) ->
          case last.calls == step.calls && similar(last, step, found) {
            True -> watch.streak + 1
            False -> 1
          }
        None -> 1
      }
      case streak >= steps {
        True -> #(reset, Some(Repeated(steps, step.calls)))
        False -> #(Watch(Some(found), Some(step), streak), None)
      }
    }
  }
}

/// What the model is told; the user sees the same note in the transcript.
pub fn note(repeated: Repeated) -> String {
  "Your last "
  <> int.to_string(repeated.steps)
  <> " steps called the same bindings ("
  <> string.join(repeated.calls, ", ")
  <> ") with nearly the same code each time, so you may be repeating yourself. "
  <> "Check whether the last results changed anything; if they did not, try a different approach, "
  <> "or stop and say what is blocking you."
}

/// A step's bindings and code, or `None` when its cells called no binding
/// that does more than wait.
fn signature(cells: List(Cell)) -> Option(Step) {
  let calls =
    list.flat_map(cells, fn(cell) { cell.calls })
    |> list.unique
    |> list.sort(string.compare)
  case calls == [] || list.all(calls, list.contains(waiting, _)) {
    True -> None
    False -> {
      let code =
        list.map(cells, fn(cell) { cell.code })
        |> string.join("\n")
        |> text_scalars.take(compared)
      Some(Step(calls, code))
    }
  }
}

fn similar(last: Step, step: Step, found: Settings) -> Bool {
  at_least(last.code, step.code, int.to_float(found.similarity) /. 100.0)
}

/// Whether Python's `difflib.SequenceMatcher(None, a, b).ratio()` is at
/// least `threshold`.
@external(erlang, "albedo_similarity", "at_least")
fn at_least(a: String, b: String, threshold: Float) -> Bool

fn load() -> Settings {
  case settings.load_section(section()) {
    Ok(found) -> found
    Error(_) -> Settings(settings.Limited(default_steps), default_similarity)
  }
}

const default_steps = 8

const default_similarity = 80

fn steps_setting() -> settings.Setting(settings.Limit) {
  settings.limit(
    "steps",
    "Repeating steps",
    "How many consecutive steps of a turn that call the same bindings with nearly the same code tell the model it may be repeating itself. -1 never tells it.",
    settings.Limited(default_steps),
    2,
    1000,
  )
}

fn similarity_setting() -> settings.Setting(Int) {
  settings.whole(
    "similarity",
    "Code similarity",
    "How alike, in percent, one step's code must be to the step before it to count as a repeat (difflib's ratio).",
    default_similarity,
    1,
    100,
  )
}

/// The `repetition` section, which the daemon declares itself.
pub fn section() -> settings.Section(Settings) {
  settings.section(
    "repetition",
    "Repeating steps",
    settings.Agents,
    [settings.field(steps_setting()), settings.field(similarity_setting())],
    {
      use steps <- settings.value(steps_setting())
      use similarity <- settings.value(similarity_setting())
      decode.success(Settings(steps, similarity))
    },
    Ok,
  )
}
