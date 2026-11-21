//// fix(anthropic): a replayed `tool_use` block. Messages takes only an
//// object as `input`, so arguments a provider sent broken or as another JSON
//// value must replay as empty input, or every later request in the session is
//// refused. Object arguments must keep their content.

import albedo_anthropic/content
import albedo_anthropic/request
import gleam/dynamic/decode
import gleam/json
import gleam/list

pub fn only_object_arguments_keep_their_input_test() -> Nil {
  [
    #(
      "{\"code\":\"print(42)\",\"n\":[1,null]}",
      "{\"code\":\"print(42)\",\"n\":[1,null]}",
    ),
    #("{}", "{}"),
    #("{broken", "{}"),
    #("", "{}"),
    #("[1]", "{}"),
    #("null", "{}"),
    #("\"x\"", "{}"),
  ]
  |> list.each(fn(case_) {
    let block =
      request.tool_use_block("toolu_1", "python", case_.0)
      |> content.to_json
      |> json.to_string
    let assert Ok(input) =
      json.parse(block, decode.at(["input"], decode.dynamic))
    let assert Ok(expected) = json.parse(case_.1, decode.dynamic)
    assert input == expected as case_.0
  })
}
