//// Chat Completions tool calls streamed as fragments, in index order or
//// interleaved, with ids that may repeat. The defects: a call announced with
//// an id other than the one its turn publishes, announced twice or after its
//// first argument fragment, or two published calls sharing an id. A client
//// relaying the stream would then answer a call the turn does not have.

import albedo_model as types
import albedo_openai/stream
import albedo_property
import albedo_sse as sse
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck.{type Generator}

type Call {
  Call(id: String, name: String, fragments: List(String))
}

pub fn announced_calls_are_the_calls_the_turn_publishes_test() -> Nil {
  use #(calls, interleave) <- albedo_property.run(
    200,
    qcheck.tuple2(
      qcheck.generic_list(call(), qcheck.bounded_int(1, 4)),
      qcheck.bool(),
    ),
  )
  let #(events, turn) = read(chunks(calls, interleave))
  let assert Some(turn) = turn
  let expected = expected_calls(calls)
  assert turn.tool_calls == expected
  let ids = list.map(turn.tool_calls, fn(call) { call.id })
  assert list.unique(ids) == ids
  let announced =
    list.filter_map(events, fn(event) {
      case event {
        types.CallStarted(index, id, name) -> Ok(#(index, #(id, name)))
        _ -> Error(Nil)
      }
    })
  assert announced
    == list.index_map(expected, fn(call, index) {
      #(index, #(call.id, call.name))
    })
    |> list.sort(fn(a, b) {
      int.compare(position(events, a.0), position(events, b.0))
    })
  list.index_map(calls, fn(_, index) {
    let streamed =
      list.filter_map(events, fn(event) {
        case event {
          types.ArgumentsDelta(i, _, text) if i == index -> Ok(text)
          _ -> Error(Nil)
        }
      })
    let assert Ok(published) = list.drop(expected, index) |> list.first
    assert string.concat(streamed) == published.arguments
    assert first_fragment(events, index) > position(events, index)
  })
  Nil
}

fn expected_calls(calls: List(Call)) -> List(types.ToolCall) {
  // A call whose id an earlier call already took is renamed by its index.
  list.index_fold(calls, [], fn(taken, call, index) {
    let id = case
      list.any(taken, fn(other: types.ToolCall) { other.id == call.id })
    {
      True -> call.id <> "_" <> int.to_string(index)
      False -> call.id
    }
    [types.ToolCall(id, call.name, string.concat(call.fragments)), ..taken]
  })
  |> list.reverse
}

/// Where call `index` was announced among the events.
fn position(events: List(types.Event), index: Int) -> Int {
  find(events, fn(event) {
    case event {
      types.CallStarted(i, ..) -> i == index
      _ -> False
    }
  })
}

fn first_fragment(events: List(types.Event), index: Int) -> Int {
  find(events, fn(event) {
    case event {
      types.ArgumentsDelta(i, ..) -> i == index
      _ -> False
    }
  })
}

fn find(events: List(types.Event), matches: fn(types.Event) -> Bool) -> Int {
  list.index_fold(events, -1, fn(found, event, at) {
    case found < 0 && matches(event) {
      True -> at
      False -> found
    }
  })
  |> fn(found) {
    case found < 0 {
      True -> list.length(events)
      False -> found
    }
  }
}

// ---- the stream --------------------------------------------------------------

/// Each call's first fragment names it; the rest carry only arguments.
fn chunks(calls: List(Call), interleave: Bool) -> List(String) {
  let per_call =
    list.index_map(calls, fn(call, index) {
      let #(head, tail) = case call.fragments {
        [] -> #("", [])
        [head, ..tail] -> #(head, tail)
      }
      [
        json.object([
          #("index", json.int(index)),
          #("id", json.string(call.id)),
          #("type", json.string("function")),
          #(
            "function",
            json.object([
              #("name", json.string(call.name)),
              #("arguments", json.string(head)),
            ]),
          ),
        ]),
        ..list.map(tail, fn(text) {
          json.object([
            #("index", json.int(index)),
            #("function", json.object([#("arguments", json.string(text))])),
          ])
        })
      ]
    })
  let ordered = case interleave {
    False -> list.flatten(per_call)
    True -> alternate(per_call)
  }
  list.flatten([
    list.map(ordered, fn(fragment) { chunk([fragment], json.null()) }),
    [chunk([], json.string("tool_calls")), "[DONE]"],
  ])
}

fn chunk(fragments: List(json.Json), finish: json.Json) -> String {
  json.object([
    #("id", json.string("chat_1")),
    #(
      "choices",
      json.preprocessed_array([
        json.object([
          #("index", json.int(0)),
          #(
            "delta",
            json.object(case fragments {
              [] -> []
              _ -> [#("tool_calls", json.preprocessed_array(fragments))]
            }),
          ),
          #("finish_reason", finish),
        ]),
      ]),
    ),
  ])
  |> json.to_string
}

fn alternate(lists: List(List(a))) -> List(a) {
  case list.filter(lists, fn(items) { items != [] }) {
    [] -> []
    lists ->
      list.append(
        list.filter_map(lists, list.first),
        alternate(list.map(lists, list.drop(_, 1))),
      )
  }
}

fn read(
  chunks: List(String),
) -> #(List(types.Event), option.Option(types.Turn)) {
  let #(_, events, turn) =
    list.fold(
      chunks,
      #(stream.new(types.ChatCompletions), [], None),
      fn(acc, data) {
        let #(state, events, _) = acc
        let assert Ok(#(state, new, turn)) =
          stream.feed(state, sse.Event("", data))
        #(state, list.append(events, new), turn)
      },
    )
  #(events, turn)
}

// ---- generators --------------------------------------------------------------

fn call() -> Generator(Call) {
  use id <- qcheck.bind(one_of(["call_a", "call_b", "call_a_1"]))
  use name <- qcheck.bind(one_of(["alpha", "beta"]))
  use value <- qcheck.bind(one_of(["{}", "{\"q\":\"é\"}", "{\"a\":[1,2]}"]))
  use cuts <- qcheck.map(qcheck.generic_list(
    qcheck.bounded_int(1, 4),
    qcheck.bounded_int(0, 3),
  ))
  Call(id, name, split(value, cuts))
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
