//// The rows before a turn's cut, held as what the turn's history needs of
//// them once its strategy reads only the rows from the cut on (its
//// horizon). The turn loads only those rows and stands in placeholders for
//// the rest, keeping the newest entry before the cut real. `exact` says
//// when the loop's comparisons of a request with its history could differ
//// from the whole history's, and reads in what they need.

import albedo/history/conversation
import albedo/kernel/result_view
import albedo_model as types
import albedo_sdk/compaction
import albedo_sdk/transcript
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}

/// Where a prefix was cut and what it was read under. A prefix read under
/// another key no longer describes the rows.
pub type Key {
  Key(
    cut: Int,
    provider: String,
    protocol: types.Protocol,
    renames: List(conversation.ProfileRename),
    revision: Int,
  )
}

/// The projected inputs of the rows before the cut: how many, the newest,
/// where each user message is and what the other inputs are, by
/// fingerprint, and the ids of their python calls.
pub opaque type Prefix {
  Prefix(
    key: Key,
    count: Int,
    last: transcript.Entry,
    users: Dict(Int, List(#(Int, Int))),
    others: Set(Int),
    cells: Set(String),
  )
}

/// A turn's prefix, how to read single rows before its cut, and how to read
/// the turn's whole history, chronological, when it must.
pub opaque type Window {
  Window(
    prefix: Prefix,
    rows: fn(List(Int)) -> Result(List(transcript.Entry), String),
    read: fn() -> Result(List(transcript.Entry), String),
  )
}

/// Splits chronological `entries` at the first input of the key's cut row;
/// the inputs before it are the prefix. `Error` when there is none, or the
/// cut row's inputs do not begin there.
pub fn split(
  entries: List(transcript.Entry),
  key: Key,
) -> Result(#(Prefix, List(transcript.Entry)), Nil) {
  let #(before, rest) = list.split_while(entries, before_cut(_, key.cut))
  case list.reverse(before), rest {
    [last, ..], [transcript.Entry(source: Some(first), ..), ..]
      if first.seq == key.cut
    -> {
      let inputs = list.map(before, fn(entry) { entry.input })
      let others =
        list.filter_map(inputs, fn(input) {
          case input {
            types.User(_) -> Error(Nil)
            _ -> Ok(fingerprint(input))
          }
        })
      Ok(#(
        Prefix(
          key,
          list.length(before),
          last,
          users(before),
          set.from_list(others),
          result_view.cell_calls(inputs),
        ),
        rest,
      ))
    }
    _, _ -> Error(Nil)
  }
}

/// Each text a user message before the cut holds, with the index and row
/// of each message that holds it, oldest first.
fn users(before: List(transcript.Entry)) -> Dict(Int, List(#(Int, Int))) {
  list.index_fold(before, dict.new(), fn(users, entry, index) {
    case entry.input, entry.source {
      types.User(_), Some(source) ->
        dict.upsert(users, fingerprint(entry.input), fn(held) {
          [#(index, source.seq), ..option.unwrap(held, [])]
        })
      _, _ -> users
    }
  })
  |> dict.map_values(fn(_, held) { list.reverse(held) })
}

/// Whether `entry` comes before the cut: a row before it, or what a
/// projection merged before the cut row's first input.
fn before_cut(entry: transcript.Entry, cut: Int) -> Bool {
  case entry.source {
    Some(source) -> source.seq < cut
    None -> True
  }
}

pub fn key(prefix: Prefix) -> Key {
  prefix.key
}

/// The turn's newest-first history: `tail`, read from the cut on, then the
/// prefix's newest entry and a placeholder for each input before it.
pub fn history(
  prefix: Prefix,
  tail: List(transcript.Entry),
) -> List(transcript.Entry) {
  list.flatten([tail, [prefix.last], list.repeat(placeholder, prefix.count - 1)])
}

const placeholder_input =
  types.User("\u{0}albedo: an input before this turn's cut\u{0}")

/// What stands for each input before the cut but the newest. `exact` reads
/// the whole history for a request that holds it.
const placeholder =
  transcript.Entry(placeholder_input, None, None, None, None, None, False)

pub fn window(
  prefix: Prefix,
  rows: fn(List(Int)) -> Result(List(transcript.Entry), String),
  read: fn() -> Result(List(transcript.Entry), String),
) -> Window {
  Window(prefix, rows, read)
}

/// How many inputs the prefix projects to, its newest included.
pub fn count(window: Window) -> Int {
  window.prefix.count
}

/// `history` as the loop may compare `items`, what a strategy made of it,
/// with it: with each user message before the cut that one of them could
/// match read in. None when the loop must read the whole history instead: an
/// item could match another input before the cut or is a placeholder, or a
/// tool result in the history reads as a cell's only because of a python
/// call before the cut.
pub fn exact(
  window: Window,
  history: List(transcript.Entry),
  items: List(types.Input),
) -> Result(Option(List(transcript.Entry)), String) {
  let Prefix(count:, users:, others:, cells:, ..) = window.prefix
  let tail = list.take(history, list.length(history) - count)
  let chronological = list.reverse(history)
  let shared =
    compaction.common_suffix(
      list.map(chronological, fn(entry) { entry.input }),
      items,
    )
  let kept = list.take(items, list.length(items) - shared)
  let rows =
    list.try_fold(kept, [], fn(rows, item) {
      case item {
        _ if item == placeholder_input -> Error(Nil)
        types.User(_) ->
          Ok(list.append(
            dict.get(users, fingerprint(item)) |> result.unwrap([]),
            rows,
          ))
        _ ->
          case set.contains(others, fingerprint(item)) {
            True -> Error(Nil)
            False -> Ok(rows)
          }
      }
    })
  case reads_differently(cells, tail), rows {
    True, _ | _, Error(Nil) -> Ok(None)
    False, Ok([]) -> Ok(Some(history))
    False, Ok(rows) -> {
      let rows = list.unique(rows)
      use read <- result.map(window.rows(list.map(rows, fn(row) { row.1 })))
      let read =
        dict.from_list(list.zip(list.map(rows, fn(row) { row.0 }), read))
      let prefix =
        list.take(chronological, count)
        |> list.index_map(fn(entry, index) {
          dict.get(read, index) |> result.unwrap(entry)
        })
      Some(list.append(tail, list.reverse(prefix)))
    }
  }
}

/// Whether a tool result in `tail`, the history from the cut on, reads as a
/// cell's only because a python call before the cut used its id. A request
/// renders only its own inputs, so it is never affected.
fn reads_differently(cells: Set(String), tail: List(transcript.Entry)) -> Bool {
  let inputs = list.map(tail, fn(entry) { entry.input })
  let own = result_view.cell_calls(inputs)
  list.any(inputs, fn(input) {
    case input {
      types.ToolOutput(id, _, _) ->
        set.contains(cells, id) && !set.contains(own, id)
      _ -> False
    }
  })
}

/// `history`, newest first as `history` built it, with the prefix read
/// whole in place of its placeholders.
pub fn whole(
  window: Window,
  history: List(transcript.Entry),
) -> Result(List(transcript.Entry), String) {
  use entries <- result.map(window.read())
  let prefix = list.take_while(entries, before_cut(_, window.prefix.key.cut))
  let tail = list.take(history, list.length(history) - window.prefix.count)
  list.append(tail, list.reverse(prefix))
}

/// A 32-bit hash: two inputs with different fingerprints differ, and a
/// shared one only costs a read.
fn fingerprint(input: types.Input) -> Int {
  phash2(input, 4_294_967_296)
}

@external(erlang, "erlang", "phash2")
fn phash2(input: types.Input, range: Int) -> Int
