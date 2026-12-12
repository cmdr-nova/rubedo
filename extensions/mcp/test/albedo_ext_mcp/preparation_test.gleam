//// What a session is told of a configured server that did not connect: a
//// reason albedo knows, such as the protocol versions a server lists when
//// it speaks none albedo speaks, travels with the server into its warning
//// (2026-07-28 basic/versioning: surface an error when no compatible version
//// exists).

import albedo_ext_mcp/preparation
import gleam/dynamic
import gleam/list

pub fn an_incompatible_server_is_warned_about_with_why_test() -> Nil {
  let reason =
    "the MCP server refused every protocol albedo speaks with it; it lists 2027-01-01"
  let described =
    preparation.describe(
      [],
      [
        #("refuser", dynamic.nil(), preparation.Incompatible(reason)),
        #("down", dynamic.nil(), preparation.Unavailable),
        #("locked", dynamic.nil(), preparation.NeedsSignIn("sign in")),
      ],
      "mcp",
    )
  assert list.map(described.unavailable, preparation.unavailable_warning)
    == [
      "MCP server 'refuser' is unavailable ("
        <> reason
        <> "); its tools join the session once it connects",
      "MCP server 'down' is unavailable; its tools join the session once it connects",
    ]
}
