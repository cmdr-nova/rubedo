//// The model loop runs any tool calls a turn carries, whatever its finish. A
//// reply stopped at its token limit, or refused, never finished its calls, so
//// the reducer must not publish them, nor replay their blocks without results.

import albedo_anthropic/stream
import albedo_model as types
import albedo_model/cost
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string

pub fn a_tool_call_cut_by_the_token_limit_is_not_published_test() -> Nil {
  list.each(["max_tokens", "refusal", "pause_turn"], fn(reason) {
    let assert Ok(turn) =
      read([
        "{\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"usage\":{\"input_tokens\":3}}}",
        "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"running it\"}}",
        "{\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"python\",\"input\":{}}}",
        "{\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"code\\\":\\\"rm\"}}",
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\""
          <> reason
          <> "\"},\"usage\":{\"output_tokens\":9}}",
        "{\"type\":\"message_stop\"}",
      ])
      as { reason <> " fails the turn" }
    assert turn.tool_calls == []
    assert turn.finish != types.ToolCalls
    let assert [item] = turn.output
    let replayed = types.replay_json(item) |> json_text
    assert !string.contains(replayed, "toolu_1")
    assert string.contains(replayed, "running it")
  })
}

pub fn a_call_cut_before_its_input_is_not_run_with_empty_input_test() -> Nil {
  let assert Ok(turn) =
    read([
      "{\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\"}}",
      "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"python\",\"input\":{}}}",
      "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"}}",
      "{\"type\":\"message_stop\"}",
    ])
  assert turn.tool_calls == []
  assert turn.finish == types.LengthLimit
}

fn read(payloads: List(String)) -> Result(types.Turn, types.Error) {
  let reducer = stream.reducer("claude-fixture", [], cost.none)
  list.fold(payloads, #(reducer, Error(types.UnexpectedEnd)), fn(state, data) {
    let #(reducer, result) = state
    case result {
      Ok(_) -> state
      Error(types.UnexpectedEnd) ->
        case reducer.feed(data) {
          Ok(#(next, _, Some(turn))) -> #(next, Ok(turn))
          Ok(#(next, _, None)) -> #(next, Error(types.UnexpectedEnd))
          Error(error) -> #(reducer, Error(error))
        }
      Error(_) -> state
    }
  }).1
}

fn json_text(value: json.Json) -> String {
  json.to_string(value)
}
