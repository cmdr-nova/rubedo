//// Transfer-coding names are case-insensitive (RFC 9112 section 7), so a
//// client that spells `Chunked` sends a valid chunked body. The daemon
//// refused it as an unsupported transfer encoding. A field value also
//// excludes the whitespace around it, which Erlang's parser keeps.

import albedo/lifecycle/server
import gleam/option.{type Option, None, Some}

fn framing(coding: String) -> Result(Option(Int), #(Int, String)) {
  server.body_length(
    [#("transfer-encoding", coding)],
    1024,
    fn(status, code, _) { #(status, code) },
  )
}

pub fn chunked_is_matched_without_case_or_surrounding_space_test() -> Nil {
  assert framing("chunked") == Ok(None)
  assert framing("Chunked") == Ok(None)
  assert framing("CHUNKED \t") == Ok(None)
  assert framing("identity") == Error(#(400, "unsupported_transfer_encoding"))
  assert framing("gzip, chunked")
    == Error(#(400, "unsupported_transfer_encoding"))
}

pub fn content_length_ignores_surrounding_space_test() -> Nil {
  let length = fn(value) {
    server.body_length([#("content-length", value)], 1024, fn(status, code, _) {
      #(status, code)
    })
  }
  assert length("2 ") == Ok(Some(2))
  assert length("+2") == Error(#(400, "invalid_request"))
}
