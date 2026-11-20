//// Replaying a mixed call message must repair only malformed arguments.
//// E2E tool streams do not preserve arbitrary provider-specific replay fields.

import albedo_model as types
import albedo_openai/request
import gleam/dynamic/decode
import gleam/json

pub fn mixed_chat_calls_keep_other_fields_and_stored_replay_test() -> Nil {
  let raw =
    "{\"role\":\"assistant\",\"content\":null,\"provider_extra\":{\"token\":7},\"tool_calls\":[{\"id\":\"bad\",\"type\":\"function\",\"extra\":true,\"function\":{\"name\":\"python\",\"arguments\":\"{broken\",\"extra\":9}},{\"id\":\"good\",\"type\":\"function\",\"function\":{\"name\":\"python\",\"arguments\":\"{ \\\"code\\\" : 42 }\"}}]}"
  let assert Ok(item) =
    json.parse(raw, types.replay_decoder(types.ChatCompletions))
  let original = json.to_string(types.replay_json(item))
  let assert Ok([encoded]) =
    request.inputs(types.ChatCompletions, [types.Replay(item)])
  let encoded = json.to_string(encoded)
  let assert Ok(calls) =
    json.parse(encoded, decode.at(["tool_calls"], decode.list(decode.dynamic)))
  let assert [bad, good] = calls
  assert decode.run(bad, decode.at(["function", "arguments"], decode.string))
    == Ok("{}")
  assert decode.run(good, decode.at(["function", "arguments"], decode.string))
    == Ok("{ \"code\" : 42 }")
  assert decode.run(bad, decode.at(["extra"], decode.bool)) == Ok(True)
  assert decode.run(bad, decode.at(["function", "extra"], decode.int)) == Ok(9)
  assert json.parse(encoded, decode.at(["provider_extra", "token"], decode.int))
    == Ok(7)
  assert json.to_string(types.replay_json(item)) == original
}
