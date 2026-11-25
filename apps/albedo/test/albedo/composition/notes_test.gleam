//// The notes layer against a model of what the model's notes hold, over
//// generated sequences of turns, compactions and projections. Catches a
//// rewrite that loses the previous notes, retells history an earlier rewrite
//// already covered, or skips history a failed rewrite left uncovered; notes
//// that do not lead the request right after the strategy's folds; a failed
//// rewrite that fails the compaction or replaces the notes; and a cached
//// replay that is not tried first. The layer only sees a `Context` and a
//// strategy's `Prepared`, so it runs here with a scripted summarizer; its
//// store needs albedo's core tables, which the extension's own test root does
//// not have.

import albedo/storage/core_store
import albedo/support/store_fixture
import albedo_ext_notes/extension as notes
import albedo_ext_notes/generated/sql/extension_sql
import albedo_model as types
import albedo_model/size
import albedo_property
import albedo_sdk/compaction
import albedo_sdk/extension
import albedo_sdk/note
import albedo_sdk/storage
import albedo_sdk/store
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleeunit/should
import qcheck

type Op {
  Turn
  /// The strategy compacts, keeping the newest `keep` units verbatim.
  /// `fail` is which rewrites fail: none, a cached replay only, or all.
  Compact(keep: Int, replay: Bool, fail: Fail)
  Project
}

type Fail {
  Never
  ReplayOnly
  Always
}

fn op_generator() -> qcheck.Generator(Op) {
  qcheck.from_weighted_generators(#(4, qcheck.return(Turn)), [
    #(3, {
      use keep <- qcheck.bind(qcheck.bounded_int(1, 3))
      use replay <- qcheck.bind(qcheck.bool())
      use fail <- qcheck.map(
        qcheck.from_weighted_generators(#(3, qcheck.return(Never)), [
          #(1, qcheck.return(ReplayOnly)),
          #(1, qcheck.return(Always)),
        ]),
      )
      Compact(keep, replay, fail)
    }),
    #(1, qcheck.return(Project)),
  ])
}

/// What the model's notes hold: their text, and how many history inputs the
/// last successful rewrite covered.
type Model {
  Model(history: List(types.Input), notes: Option(String), covered: Int)
}

type Asked {
  Asked(
    previous: Option(String),
    evicted: List(types.Input),
    replay: Option(List(types.Input)),
  )
}

const fold = types.User("<stored fold>")

fn units(history: List(types.Input)) -> Int {
  list.count(history, compaction.is_user)
}

/// The newest `keep` units of `history`.
fn tail(history: List(types.Input), keep: Int) -> List(types.Input) {
  let drop = int.max(0, units(history) - keep)
  history |> list.drop(2 * drop)
}

fn context(
  ledger: store.Store,
  log: Subject(Asked),
  replay: Bool,
  fail: Fail,
  current: List(types.Input),
  written: String,
) -> compaction.Context {
  compaction.Context(
    session: "notes",
    model: "model",
    source: "model",
    capacity: Some(compaction.Capacity(1_000_000, "test")),
    session_window: None,
    force: True,
    summarize: fn(request: compaction.SummaryRequest) {
      process.send(
        log,
        Asked(request.previous, request.evicted, request.replay),
      )
      case fail, request.replay {
        Always, _ | ReplayOnly, Some(_) ->
          Error(compaction.Failed("scripted failure"))
        _, _ -> Ok(compaction.Summary(written, False, None))
      }
    },
    prior: fn(history) { Ok(compaction.Prior([], history)) },
    images: types.any_images,
    compacting: fn(_) { Nil },
    project: compaction.unprojected,
    replayable: fn() { replay },
    current: case replay {
      True -> Some(current)
      False -> None
    },
    storage: storage.new(ledger, "notes", notes.tables),
    sizing: compaction.estimated_sizing(
      size.Route("", "notes-test", size.by_bytes),
      "",
      [],
    ),
  )
}

fn observation() -> compaction.Observation {
  compaction.Observation("fake", "ok", "fake", "", None, None, None, None, None)
}

fn drain(log: Subject(Asked), asked: List(Asked)) -> List(Asked) {
  case process.receive(log, 0) {
    Ok(one) -> drain(log, [one, ..asked])
    Error(Nil) -> list.reverse(asked)
  }
}

fn layer() -> compaction.Notes {
  let assert [plugin] =
    list.filter_map(notes.extension().plugins, fn(plugin) {
      case plugin {
        extension.NotesPlugin(layer) -> Ok(layer)
        _ -> Error(Nil)
      }
    })
  plugin
}

fn step(
  ledger: store.Store,
  layer: compaction.Notes,
  model: Model,
  op: Op,
  index: Int,
) -> Model {
  case op {
    Turn -> {
      let n = int.to_string(index)
      Model(
        ..model,
        history: list.append(model.history, [
          types.User("question " <> n),
          types.Assistant("answer " <> n),
        ]),
      )
    }
    Project -> {
      let log = process.new_subject()
      let kept = tail(model.history, 1)
      let assert Ok(prepared) =
        layer.project(
          context(ledger, log, False, Never, [], ""),
          model.history,
          compaction.Prepared([fold, ..kept], Some(observation()), False, 1),
        )
      drain(log, []) |> should.equal([])
      check_shown(prepared, model, kept)
      model
    }
    Compact(keep, replay, fail) -> {
      let log = process.new_subject()
      let kept = tail(model.history, keep)
      let evicted =
        list.take(model.history, list.length(model.history) - list.length(kept))
      let written = "notes after step " <> int.to_string(index) <> "."
      let current = list.append(model.history, [types.User("current")])
      let assert Ok(prepared) =
        layer.compact(
          context(ledger, log, replay, fail, current, written),
          model.history,
          compaction.Prepared([fold, ..kept], Some(observation()), True, 1),
        )
      let fresh = list.drop(evicted, model.covered)
      let separate = Asked(model.notes, fresh, None)
      let #(want_asked, succeeds) = case fresh, replay, fail {
        [], _, _ -> #([], False)
        _, True, Never -> #([Asked(None, [], Some(current))], True)
        _, True, ReplayOnly -> #(
          [Asked(None, [], Some(current)), separate],
          True,
        )
        _, True, Always -> #([Asked(None, [], Some(current)), separate], False)
        _, False, Always -> #([separate], False)
        _, False, _ -> #([separate], True)
      }
      drain(log, []) |> should.equal(want_asked)
      let model = case succeeds {
        True ->
          Model(..model, notes: Some(written), covered: list.length(evicted))
        False -> model
      }
      check_shown(prepared, model, kept)
      // A failed rewrite says so, and the compaction still stands.
      let assert Some(seen) = prepared.observation
      string.contains(seen.source, "notes refresh failed")
      |> should.equal(fresh != [] && !succeeds)
      prepared.compacted |> should.be_true
      model
    }
  }
}

/// The notes lead the request right after the strategy's folds, and nothing
/// else moves.
fn check_shown(
  prepared: compaction.Prepared,
  model: Model,
  kept: List(types.Input),
) -> Nil {
  case model.notes {
    None -> prepared.inputs |> should.equal([fold, ..kept])
    Some(text) -> {
      let assert [first, types.User(handoff), ..rest] = prepared.inputs
      #(first, rest) |> should.equal(#(fold, kept))
      note.is_from("compaction notes", handoff) |> should.be_true
      string.contains(handoff, text) |> should.be_true
    }
  }
}

pub fn notes_follow_what_each_compaction_evicted_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(Nil) =
    storage.query(
      storage.new(ledger, "notes", notes.tables),
      extension_sql.initialise_schema,
    )
  let layer = layer()
  use ops <- albedo_property.run(
    120,
    qcheck.generic_list(op_generator(), qcheck.bounded_int(0, 14)),
  )
  let assert Ok(Nil) =
    store_fixture.write(ledger, "DELETE FROM compaction_notes", [])
  list.index_fold(ops, Model([], None, 0), fn(model, op, index) {
    step(ledger, layer, model, op, index)
  })
  Nil
}
