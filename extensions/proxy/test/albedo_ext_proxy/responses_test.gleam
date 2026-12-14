//// The Responses route's conversation and events, without a daemon. The
//// defects: a continued request that loses or reorders the chain it names,
//// or that keeps a chain's instructions only on its first turn (so a
//// provider's prompt cache misses on every later one); a provider thread
//// continued after the instructions or tools changed, or after the client
//// rewrote what the model said; a kept response that does not read back as
//// it was; and a stream whose sequence numbers, item ids or final snapshot
//// disagree with what it streamed.

import albedo_ext_proxy/chains
import albedo_ext_proxy/chat
import albedo_ext_proxy/generated/sql/chains_sql
import albedo_ext_proxy/responses
import albedo_model as types
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string

fn request(body: String) -> responses.Request {
  let assert Ok(raw) = json.parse(body, decode.dynamic)
  let assert Ok(request) = responses.parse(raw)
  request
}

fn answer(text: String) -> types.ReplayItem {
  let assert Ok(item) =
    json.parse(
      "{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\""
        <> text
        <> "\"}]}",
      types.replay_decoder(types.Responses),
    )
  item
}

/// A kept first turn: "be brief" as the chain's system message, "hi"
/// answered with "hello" under the provider's reply "msg_1".
fn first(fingerprint: String) -> chains.Response {
  chains.Response(
    id: "resp_1",
    previous: None,
    profile: "p",
    system: Some("be brief"),
    fingerprint:,
    thread: Some("msg_1"),
    input: [types.User("hi")],
    output: [answer("hello")],
  )
}

fn inputs(prepared: responses.Prepared) -> List(types.Input) {
  let #(history, _) = chat.history(prepared.completion, Ok(dict.new()))
  list.map(history, fn(entry) { entry.input })
}

pub fn a_continued_request_reads_the_chain_then_its_new_input_test() -> Nil {
  let opening =
    request(
      "{\"model\":\"p/m\",\"input\":[{\"role\":\"system\",\"content\":\"be brief\"},{\"role\":\"user\",\"content\":\"hi\"}]}",
    )
  let assert Ok(started) = responses.prepare(opening, [], "resp_1")
  assert started.completion.request.instructions == Some("be brief")
  assert inputs(started) == [types.User("hi")]
  assert started.kept.system == Some("be brief")
  assert started.kept.input == [types.User("hi")]
  assert started.completion.request.options.thread == Some(types.StartThread)

  let next =
    request(
      "{\"model\":\"p/m\",\"previous_response_id\":\"resp_1\",\"input\":\"and you?\"}",
    )
  let chain = [first(started.kept.fingerprint)]
  let assert Ok(continued) = responses.prepare(next, chain, "resp_2")
  // The chain's system message stays its instructions, as on its first turn.
  assert continued.completion.request.instructions == Some("be brief")
  assert inputs(continued)
    == [types.User("hi"), types.Replay(answer("hello")), types.User("and you?")]
  // Only what the request added is kept with it.
  assert continued.kept.input == [types.User("and you?")]
  assert continued.kept.previous == Some("resp_1")
  assert continued.kept.system == None
  assert continued.completion.request.options.thread
    == Some(types.ContinueThread("msg_1"))
}

pub fn a_provider_thread_continues_only_what_it_was_created_with_test() -> Nil {
  let opening =
    request(
      "{\"model\":\"p/m\",\"input\":[{\"role\":\"developer\",\"content\":\"be brief\"},{\"role\":\"user\",\"content\":\"hi\"}]}",
    )
  let assert Ok(started) = responses.prepare(opening, [], "resp_1")
  let chain = [first(started.kept.fingerprint)]
  let thread = fn(body) {
    let assert Ok(prepared) = responses.prepare(request(body), chain, "resp_2")
    prepared.completion.request.options.thread
  }
  assert thread(
      "{\"model\":\"p/m\",\"previous_response_id\":\"resp_1\",\"input\":\"go on\"}",
    )
    == Some(types.ContinueThread("msg_1"))
  // New instructions, new tools, another profile: a new thread.
  assert thread(
      "{\"model\":\"p/m\",\"previous_response_id\":\"resp_1\",\"instructions\":\"be loud\",\"input\":\"go on\"}",
    )
    == Some(types.StartThread)
  assert thread(
      "{\"model\":\"p/m\",\"previous_response_id\":\"resp_1\",\"tools\":[{\"type\":\"function\",\"name\":\"ls\"}],\"input\":\"go on\"}",
    )
    == Some(types.StartThread)
  assert thread(
      "{\"model\":\"q/m\",\"previous_response_id\":\"resp_1\",\"input\":\"go on\"}",
    )
    == Some(types.StartThread)
  // The client wrote an assistant turn the provider's thread does not hold.
  assert thread(
      "{\"model\":\"p/m\",\"previous_response_id\":\"resp_1\",\"input\":[{\"role\":\"assistant\",\"content\":\"sure\"},{\"role\":\"user\",\"content\":\"go on\"}]}",
    )
    == Some(types.StartThread)
  // A response the client does not store keeps no thread either.
  assert thread(
      "{\"model\":\"p/m\",\"previous_response_id\":\"resp_1\",\"store\":false,\"input\":\"go on\"}",
    )
    == None
}

pub fn function_calls_and_their_outputs_read_as_one_turn_test() -> Nil {
  let assert Ok(prepared) =
    responses.prepare(
      request(
        "{\"model\":\"p/m\",\"input\":[{\"role\":\"user\",\"content\":\"ls\"},{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[]},{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"bash\",\"arguments\":\"{}\"},{\"type\":\"function_call\",\"call_id\":\"c2\",\"name\":\"bash\",\"arguments\":\"{}\"},{\"type\":\"function_call_output\",\"call_id\":\"c1\",\"output\":\"a\"},{\"type\":\"function_call_output\",\"call_id\":\"c2\",\"output\":[{\"type\":\"input_text\",\"text\":\"b\"}]}]}",
      ),
      [],
      "resp_1",
    )
  let assert [types.User("ls"), types.Replay(call), first, second] =
    inputs(prepared)
  assert string.contains(types.replay_json(call) |> json.to_string, "c2")
  assert first == types.ToolOutput("c1", "a", [])
  assert second == types.ToolOutput("c2", "b", [])
}

pub fn the_proxy_refuses_what_it_cannot_carry_test() -> Nil {
  let refused = fn(body) {
    let assert Ok(raw) = json.parse(body, decode.dynamic)
    case responses.parse(raw) {
      Ok(_) -> False
      Error(_) -> True
    }
  }
  assert refused(
    "{\"model\":\"p/m\",\"input\":\"hi\",\"tools\":[{\"type\":\"web_search\"}]}",
  )
  assert refused(
    "{\"model\":\"p/m\",\"input\":[{\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"file_id\":\"file_1\"}]}]}",
  )
  assert refused("{\"model\":\"p/m\",\"input\":\"hi\",\"background\":true}")
  assert !refused(
    "{\"model\":\"p/m\",\"input\":\"hi\",\"metadata\":{\"a\":\"b\"}}",
  )
}

pub fn a_kept_response_reads_back_as_it_was_test() -> Nil {
  let response =
    chains.Response(..first("f"), previous: Some("resp_0"), input: [
      types.User("hi"),
      types.ToolOutput("c1", "a", []),
    ])
  assert chains.read(chains.row(response)) == Ok(response)
  let damaged = chains_sql.ChainRow(..chains.row(response), input: <<1, 2, 3>>)
  assert chains.read(damaged) == Error(chains.Damaged("resp_1"))
}

pub fn a_missing_chain_tells_the_client_to_start_over_test() -> Nil {
  let #(status, body) = responses.previous_missing(chains.NotFound("resp_gone"))
  assert status == 400
  let body = json.to_string(body)
  assert string.contains(body, "\"code\":\"previous_response_not_found\"")
  assert string.contains(body, "\"param\":\"previous_response_id\"")
  assert string.contains(body, "resp_gone")
}

/// The events of a reply that thinks, says something and calls a tool the
/// provider announces, then one it does not.
pub fn a_stream_numbers_its_events_and_settles_what_it_streamed_test() -> Nil {
  let assert Ok(prepared) =
    responses.prepare(
      request("{\"model\":\"p/m\",\"input\":\"hi\"}"),
      [],
      "resp_1",
    )
  let reply = chat.Reply("resp_1", 7, "p/m")
  let stream = responses.stream(prepared.asked)
  let #(stream, opened) = responses.opening(stream, reply)
  let #(stream, streamed) =
    list.fold(
      [
        types.ThinkingDelta("hm"),
        types.TextDelta(0, 0, "hel"),
        types.TextDelta(0, 0, "lo"),
        types.CallStarted(3, "c1", "bash"),
        types.ArgumentsDelta(3, "c1", "{\"a\""),
      ],
      #(stream, []),
      fn(acc, event) {
        let #(stream, events) = acc
        let #(stream, more) = responses.delta(stream, event)
        #(stream, list.append(events, more))
      },
    )
  let turn =
    types.Turn(
      response_id: Some("up_1"),
      output: [answer("hello")],
      tool_calls: [
        types.ToolCall("c1", "bash", "{\"a\":1}"),
        types.ToolCall("c2", "ls", "{}"),
      ],
      usage: None,
      finish: types.ToolCalls,
      thought_ms: None,
      call_indices: [#("c1", 3)],
      thread: None,
    )
  let #(_, settled) = responses.closing(stream, reply, turn)
  let events = list.flatten([opened, streamed, settled])
  let decoded = list.map(events, fn(event) { decoded(event.data) })
  // Every event is named for its type and numbered from 0 without gaps.
  list.index_map(list.zip(events, decoded), fn(pair, index) {
    let #(event, data) = pair
    assert field(data, ["type"], decode.string) == event.name
    assert field(data, ["sequence_number"], decode.int) == index
  })
  let names = list.map(events, fn(event) { event.name })
  assert list.first(names) == Ok("response.created")
  assert list.last(names) == Ok("response.completed")
  // The final snapshot lists the items as they were streamed, by id.
  let assert Ok(last) = list.last(decoded)
  let output =
    field(
      last,
      ["response", "output"],
      decode.list({
        use id <- decode.field("id", decode.string)
        use kind <- decode.field("type", decode.string)
        decode.success(#(id, kind))
      }),
    )
  assert list.map(output, fn(item) { item.1 })
    == ["reasoning", "message", "function_call", "function_call"]
  let added =
    list.filter_map(decoded, fn(data) {
      case field(data, ["type"], decode.string) {
        "response.output_item.added" ->
          Ok(field(data, ["item", "id"], decode.string))
        _ -> Error(Nil)
      }
    })
  assert added == list.map(output, fn(item) { item.0 })
  let arguments =
    field(
      last,
      ["response", "output"],
      decode.list(decode.optional_field(
        "arguments",
        "",
        decode.string,
        decode.success,
      )),
    )
  assert arguments == ["", "", "{\"a\":1}", "{}"]
}

fn decoded(data: json.Json) -> Dynamic {
  let assert Ok(value) = json.parse(json.to_string(data), decode.dynamic)
  value
}

fn field(data: Dynamic, path: List(String), decoder: decode.Decoder(a)) -> a {
  let assert Ok(value) = decode.run(data, decode.at(path, decoder))
  value
}
