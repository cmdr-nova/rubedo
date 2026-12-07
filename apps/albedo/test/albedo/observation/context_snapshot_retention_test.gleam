//// Regression for payloads hidden inside snapshot closure environments.
//// HTTP inspection cannot observe BEAM reachability or stored-reader closures,
//// so this walks the snapshot's terms, closure environments included, after
//// the process that built it has exited.

import albedo/observation/context_snapshot
import albedo_model as types
import albedo_model/size
import albedo_openai
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string

pub fn discarded_payloads_are_not_retained_test() -> Nil {
  let built = process.new_subject()
  let producer =
    process.spawn_unlinked(fn() {
      process.send(
        built,
        capture([
          types.User("VISIBLE_SENTINEL:" <> string.repeat("v", 256)),
          replay(1, 1_048_576),
          types.UserImage("image", [inline()]),
          types.ToolOutput("call", "tool", [stored()]),
        ]),
      )
    })
  let monitor = process.monitor(producer)
  let snapshot = process.receive_forever(built)
  let assert process.ProcessDown(reason: process.Normal, ..) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive_forever
  garbage_collect()
  let snapshot = to_dynamic(snapshot)
  assert contains(snapshot, "VISIBLE_SENTINEL:")
  assert !contains(snapshot, "REPLAY_SENTINEL:")
  assert !contains(snapshot, "INLINE_SENTINEL:")
  assert !contains(snapshot, "READER_SENTINEL:")
}

fn capture(inputs: List(types.Input)) -> context_snapshot.Snapshot {
  context_snapshot.from_request(
    Some(1234),
    "fixture",
    "responses",
    types.Responses,
    size.Route("", "fixture", size.by_bytes),
    albedo_openai.request("fixture", inputs),
    None,
  )
}

/// `bytes` bytes starting with `prefix` and `index`.
fn payload(prefix: String, index: Int, bytes: Int) -> String {
  let head = prefix <> int.to_string(index) <> ":"
  head <> string.repeat("x", bytes - string.code_unit_size(head))
}

fn replay(index: Int, bytes: Int) -> types.Input {
  let encoded =
    json.to_string(
      json.object([
        #("type", json.string("reasoning")),
        #("opaque", json.string(payload("REPLAY_SENTINEL:", index, bytes))),
      ]),
    )
  let assert Ok(item) =
    json.parse(encoded, types.replay_decoder(types.Responses))
  types.Replay(item)
}

fn inline() -> types.Image {
  let assert Ok(image) =
    types.image(
      "image/png",
      payload("INLINE_SENTINEL:", 1, 1_048_576),
      10,
      10,
      786_432,
    )
  image
}

fn stored() -> types.Image {
  let sentinel = payload("READER_SENTINEL:", 1, 1_048_576)
  let assert Ok(image) =
    types.stored_image(
      "image/png",
      "stored-hash",
      1_048_576,
      fn() { Ok(sentinel) },
      10,
      10,
      786_432,
    )
  image
}

/// Whether a binary holding `prefix` is reachable from `term`, through
/// tuples, lists, maps and closure environments.
fn contains(term: Dynamic, prefix: String) -> Bool {
  let needle = <<prefix:utf8>>
  walk(term, fn(binary) { has_part(binary, needle) })
}

fn walk(term: Dynamic, matches: fn(BitArray) -> Bool) -> Bool {
  case classify(term) {
    Binary(binary) -> matches(binary)
    Many(terms) -> list.any(terms, walk(_, matches))
    Leaf -> False
  }
}

type Term {
  Binary(BitArray)
  Many(List(Dynamic))
  Leaf
}

fn classify(term: Dynamic) -> Term {
  case
    is_binary(term),
    is_tuple(term),
    is_list(term),
    is_map(term),
    is_function(term)
  {
    True, _, _, _, _ -> Binary(unsafe_bits(term))
    _, True, _, _, _ -> Many(tuple_to_list(term))
    _, _, True, _, _ -> Many(improper_list(term))
    _, _, _, True, _ ->
      Many(
        unsafe_map(term)
        |> dict.to_list
        |> list.flat_map(fn(pair) { [pair.0, pair.1] }),
      )
    _, _, _, _, True -> Many(fun_info(term, atom.create("env")).1)
    _, _, _, _, _ -> Leaf
  }
}

/// A list's elements, and the tail of an improper list as one more.
fn improper_list(term: Dynamic) -> List(Dynamic) {
  case is_list(term) && term != to_dynamic([]) {
    True -> [hd(term), ..improper_list(tl(term))]
    False ->
      case term == to_dynamic([]) {
        True -> []
        False -> [term]
      }
  }
}

fn has_part(haystack: BitArray, needle: BitArray) -> Bool {
  let size = bit_array.byte_size(needle)
  case bit_array.slice(haystack, 0, size) == Ok(needle), haystack {
    True, _ -> True
    False, <<_, rest:bytes>> -> has_part(rest, needle)
    False, _ -> False
  }
}

@external(erlang, "gleam_stdlib", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn unsafe_bits(value: Dynamic) -> BitArray

@external(erlang, "gleam_stdlib", "identity")
fn unsafe_map(value: Dynamic) -> dict.Dict(Dynamic, Dynamic)

@external(erlang, "erlang", "garbage_collect")
fn garbage_collect() -> Bool

@external(erlang, "erlang", "is_binary")
fn is_binary(term: Dynamic) -> Bool

@external(erlang, "erlang", "is_tuple")
fn is_tuple(term: Dynamic) -> Bool

@external(erlang, "erlang", "is_list")
fn is_list(term: Dynamic) -> Bool

@external(erlang, "erlang", "is_map")
fn is_map(term: Dynamic) -> Bool

@external(erlang, "erlang", "is_function")
fn is_function(term: Dynamic) -> Bool

@external(erlang, "erlang", "tuple_to_list")
fn tuple_to_list(term: Dynamic) -> List(Dynamic)

@external(erlang, "erlang", "hd")
fn hd(term: Dynamic) -> Dynamic

@external(erlang, "erlang", "tl")
fn tl(term: Dynamic) -> Dynamic

@external(erlang, "erlang", "fun_info")
fn fun_info(term: Dynamic, item: Atom) -> #(Atom, List(Dynamic))
