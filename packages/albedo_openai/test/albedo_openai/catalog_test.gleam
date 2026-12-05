//// The reasoning efforts a proxy endpoint's /models row advertises. Models
//// without the field are left out, and entries that are not strings are
//// dropped so an unexpected value never crashes decoding.

import albedo_openai/catalog
import gleam/bit_array

pub fn efforts_parse_rows_that_name_them_and_skip_the_rest_test() -> Nil {
  let body =
    bit_array.from_string(
      "{\"data\":[{\"id\":\"claude/claude-opus-5-5\",\"efforts\":[\"low\",\"medium\",\"high\",\"xhigh\",\"max\"]},{\"id\":\"gpt-4o\"},{\"id\":\"mixed\",\"efforts\":[\"low\",7,\"medium\"]}]}",
    )
  assert catalog.efforts(body)
    == [
      #("claude/claude-opus-5-5", ["low", "medium", "high", "xhigh", "max"]),
      #("mixed", ["low", "medium"]),
    ]
}
