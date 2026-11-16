//// Independent calls run side by side, each in its own linked process: a
//// caller that is stopped stops its workers with it, and a crash in one
//// worker is that item's error, not the caller's. A map started inside a
//// worker runs its items one at a time, so fan-outs that nest never put
//// more calls in flight than the outer limit.

import albedo/harness/sdk/network_context
import albedo_protect
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list

/// `run` over `items` with at most `limit` running at once, answered in the
/// items' order whatever order they finish in.
pub fn map(
  items: List(a),
  limit: Int,
  run: fn(a) -> Result(b, String),
) -> List(Result(b, String)) {
  case in_worker() {
    True ->
      list.map(items, fn(item) { albedo_protect.guarded(fn() { run(item) }) })
    False -> {
      let answers = process.new_subject()
      let #(first, waiting) =
        items
        |> list.index_map(fn(item, index) { #(index, item) })
        |> list.split(int.max(1, limit))
      list.each(first, start(answers, run, _))
      collect(answers, run, waiting, list.length(items), dict.new())
    }
  }
}

fn start(
  answers: Subject(#(Int, Result(b, String))),
  run: fn(a) -> Result(b, String),
  entry: #(Int, a),
) -> Nil {
  let #(index, item) = entry
  process.spawn(
    network_context.carried(fn() {
      let _ = put(worker_key(), True)
      process.send(answers, #(index, albedo_protect.guarded(fn() { run(item) })))
    }),
  )
  Nil
}

/// Waits for every answer, starting the next waiting item as each one
/// arrives. A worker either answers or takes the caller down with it
/// through the link, so the wait cannot outlive its workers.
fn collect(
  answers: Subject(#(Int, Result(b, String))),
  run: fn(a) -> Result(b, String),
  waiting: List(#(Int, a)),
  remaining: Int,
  done: Dict(Int, Result(b, String)),
) -> List(Result(b, String)) {
  case remaining {
    0 ->
      done
      |> dict.to_list
      |> list.sort(fn(left, right) { int.compare(left.0, right.0) })
      |> list.map(fn(entry) { entry.1 })
    _ -> {
      let #(index, answer) = process.receive_forever(answers)
      let waiting = case waiting {
        [next, ..rest] -> {
          start(answers, run, next)
          rest
        }
        [] -> []
      }
      collect(
        answers,
        run,
        waiting,
        remaining - 1,
        dict.insert(done, index, answer),
      )
    }
  }
}

fn in_worker() -> Bool {
  decode.run(get(worker_key()), decode.bool) == Ok(True)
}

fn worker_key() -> Atom {
  atom.create("albedo_concurrent_worker")
}

@external(erlang, "erlang", "put")
fn put(key: Atom, value: Bool) -> Dynamic

@external(erlang, "erlang", "get")
fn get(key: Atom) -> Dynamic
