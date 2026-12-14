//// A streamed reply's tool calls as a client reads them, against the turn the
//// provider settled. Calls arrive announced and then in fragments, or only
//// whole when the turn ends, interleaved in any order. The defects: an
//// announced call or its fragments held back until the turn ends; a call
//// whose first chunk lacks its id, type or name; a later chunk repeating an
//// id; indices not 0-based in order of first appearance; arguments lost,
//// doubled, or missing what the provider settled at the end; and the token
//// on any call but the first the client sees.

import albedo_ext_proxy/chat
import albedo_model as types
import albedo_property
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck.{type Generator}

const token = "0123456789abcdef0123456789abcdef"

type Call {
  Call(announced: Bool, name: String, fragments: List(String))
}

/// What a client accumulates for one index: the id and name its first chunk
/// gave, and the argument text of every chunk.
type Seen {
  Seen(id: String, name: String, arguments: String)
}

pub fn a_client_reads_back_the_calls_the_turn_settled_test() -> Nil {
  use #(calls, schedule) <- albedo_property.run(
    300,
    qcheck.tuple2(
      qcheck.generic_list(call(), qcheck.bounded_int(1, 4)),
      qcheck.generic_list(qcheck.bounded_int(0, 3), qcheck.bounded_int(0, 24)),
    ),
  )
  // Output indices skip and run backwards, so only first appearance can
  // number the calls.
  let indexed =
    list.index_map(calls, fn(call, i) {
      #(10 - 2 * i, "call_" <> int.to_string(i), call)
    })
  let events = interleave(list.map(indexed, events), schedule)
  let turn = settled(indexed)
  let reply = chat.Reply("chatcmpl-1", 0, "p/m")
  let #(state, streamed) =
    list.fold(events, #(chat.calls(token), []), fn(acc, event) {
      let #(state, chunks) = acc
      let #(state, chunk) = chat.delta(reply, state, event)
      #(state, list.append(chunks, option.values([chunk])))
    })
  let #(state, closing) = chat.closing(reply, state, turn, False)
  assert chat.carries(state)
  let seen = read(list.append(streamed, closing))
  let announced =
    list.filter_map(events, fn(event) {
      case event {
        types.CallStarted(index, ..) -> Ok(index)
        _ -> Error(Nil)
      }
    })
  let expected = expected_calls(indexed, announced, turn)
  assert dict.to_list(seen) |> list.sort(fn(a, b) { int.compare(a.0, b.0) })
    == expected
  check_fragments(streamed, announced, expected, indexed)
}

fn expected_calls(
  indexed: List(#(Int, String, Call)),
  announced: List(Int),
  turn: types.Turn,
) -> List(#(Int, Seen)) {
  let whole =
    list.filter_map(indexed, fn(entry) {
      case { entry.2 }.announced {
        True -> Error(Nil)
        False -> Ok(entry.0)
      }
    })
    |> list.sort(int.compare)

  list.append(announced, whole)
  |> list.index_map(fn(output_index, position) {
    let assert Ok(call) =
      list.find(turn.tool_calls, fn(call) {
        list.key_find(turn.call_indices, call.id) == Ok(output_index)
      })
    let id = case position {
      0 -> call.id <> "__albedo__" <> token
      _ -> call.id
    }
    #(position, Seen(id, call.name, call.arguments))
  })
}

fn check_fragments(
  streamed: List(json.Json),
  announced: List(Int),
  expected: List(#(Int, Seen)),
  indexed: List(#(Int, String, Call)),
) -> Nil {
  // An announced call and every fragment of it reach the client as they
  // arrive, before the turn ends.
  let early = read(streamed)
  assert dict.size(early) == list.length(announced)
  list.each(expected, fn(entry) {
    let #(position, Seen(id, name, _)) = entry
    case dict.get(early, position), list.drop(announced, position) {
      Ok(seen), [output_index, ..] -> {
        let assert Ok(#(_, _, call)) =
          list.find(indexed, fn(entry) { entry.0 == output_index })
        assert seen == Seen(id, name, string.concat(call.fragments))
      }
      Error(Nil), [] -> Nil
      _, _ -> panic as "a call was announced but not streamed"
    }
  })
}

/// A call's events: its announcement and fragments, or, for a provider that
/// never announces it, fragments the proxy cannot place.
fn events(entry: #(Int, String, Call)) -> List(types.Event) {
  let #(index, id, Call(announced, name, fragments)) = entry
  let fragments = list.map(fragments, types.ArgumentsDelta(index, name, _))
  case announced {
    True -> [types.CallStarted(index, id, name), ..fragments]
    False -> fragments
  }
}

/// The events of every call, the next taken from the call the schedule
/// picks among those with events left, in turn once it runs out.
fn interleave(
  queues: List(List(types.Event)),
  schedule: List(Int),
) -> List(types.Event) {
  case list.filter(queues, fn(queue) { queue != [] }) {
    [] -> []
    queues -> {
      let #(pick, rest) = case schedule {
        [pick, ..rest] -> #(pick % list.length(queues), rest)
        [] -> #(0, [])
      }
      let assert Ok([event, ..remaining]) =
        list.drop(queues, pick) |> list.first
      let queues =
        list.index_map(queues, fn(queue, i) {
          case i == pick {
            True -> remaining
            False -> queue
          }
        })
      [event, ..interleave(queues, rest)]
    }
  }
}

/// The turn the provider settles, in output order. An input that streamed
/// nothing settles as `{}`.
fn settled(indexed: List(#(Int, String, Call))) -> types.Turn {
  let ordered = list.sort(indexed, fn(a, b) { int.compare(a.0, b.0) })
  types.Turn(
    None,
    [],
    list.map(ordered, fn(entry) {
      let #(_, id, Call(_, name, fragments)) = entry
      types.ToolCall(id, name, case string.concat(fragments) {
        "" -> "{}"
        arguments -> arguments
      })
    }),
    None,
    types.ToolCalls,
    None,
    list.map(ordered, fn(entry) { #(entry.1, entry.0) }),
    None,
  )
}

/// The calls a client accumulates from the chunks, checking that each
/// index's first chunk names its call and no later one does.
fn read(chunks: List(json.Json)) -> Dict(Int, Seen) {
  let fragment = {
    use index <- decode.field("index", decode.int)
    use id <- decode.optional_field("id", None, decode.map(decode.string, Some))
    use kind <- decode.optional_field(
      "type",
      None,
      decode.map(decode.string, Some),
    )
    use name <- decode.optional_field(
      "function",
      None,
      decode.optional_field(
        "name",
        None,
        decode.map(decode.string, Some),
        decode.success,
      ),
    )
    use arguments <- decode.optional_field(
      "function",
      "",
      decode.optional_field("arguments", "", decode.string, decode.success),
    )
    decode.success(#(index, id, kind, name, arguments))
  }
  let decoder =
    decode.at(
      ["choices"],
      decode.list(decode.at(
        ["delta"],
        decode.optional_field(
          "tool_calls",
          [],
          decode.list(fragment),
          decode.success,
        ),
      )),
    )
  list.fold(chunks, dict.new(), fn(seen, chunk) {
    let assert Ok(deltas) = json.parse(json.to_string(chunk), decoder)
    list.fold(list.flatten(deltas), seen, fn(seen, fragment) {
      let #(index, id, kind, name, arguments) = fragment
      case dict.get(seen, index), id, kind, name {
        Error(Nil), Some(id), Some("function"), Some(name) ->
          dict.insert(seen, index, Seen(id, name, arguments))
        Ok(previous), None, None, None ->
          dict.insert(
            seen,
            index,
            Seen(..previous, arguments: previous.arguments <> arguments),
          )
        _, _, _, _ -> panic as "a call's chunk named it out of place"
      }
    })
  })
}

// ---- generators --------------------------------------------------------------

fn call() -> Generator(Call) {
  use announced <- qcheck.bind(qcheck.bool())
  use name <- qcheck.bind(one_of(["python", "read_file"]))
  use value <- qcheck.bind(one_of(["", "{}", "{\"code\":\"print('é')\"}"]))
  use cuts <- qcheck.map(qcheck.generic_list(
    qcheck.bounded_int(1, 6),
    qcheck.bounded_int(0, 4),
  ))
  Call(announced, name, split(value, cuts))
}

fn split(text: String, cuts: List(Int)) -> List(String) {
  case cuts, text {
    _, "" -> []
    [], _ -> [text]
    [size, ..rest], _ -> [
      string.slice(text, 0, size),
      ..split(string.drop_start(text, size), rest)
    ]
  }
}

fn one_of(values: List(String)) -> Generator(String) {
  let assert [first, ..rest] = values
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}
