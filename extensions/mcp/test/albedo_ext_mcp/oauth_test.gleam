//// A token response albedo cannot send is refused: only a bearer token, in
//// any case, or a response with no token type at all, is used. A present
//// type that is not a string is not taken for the bearer default.

import albedo_ext_mcp/oauth
import gleam/dict
import gleam/dynamic
import gleam/list

fn tokens(
  token_type: List(dynamic.Dynamic),
) -> dict.Dict(String, dynamic.Dynamic) {
  let fields = [#("access_token", dynamic.string("token"))]
  case token_type {
    [] -> dict.from_list(fields)
    [kind, ..] -> dict.from_list([#("token_type", kind), ..fields])
  }
}

pub fn only_bearer_tokens_are_sent_test() -> Nil {
  assert oauth.sendable(tokens([]))
  list.each(["bearer", "Bearer", "BEARER"], fn(kind) {
    assert oauth.sendable(tokens([dynamic.string(kind)]))
  })
  list.each(
    [
      dynamic.string("mac"),
      dynamic.string("DPoP"),
      dynamic.string(""),
      dynamic.int(42),
      dynamic.nil(),
      dynamic.list([dynamic.string("bearer")]),
    ],
    fn(kind) {
      assert !oauth.sendable(tokens([kind]))
    },
  )
}
