//// What a session is told of a configured server that did not connect: the
//// reason it did not, such as the protocol versions a server lists when it
//// speaks none albedo speaks, travels with the server into its warning
//// (2026-07-28 basic/versioning: surface an error when no compatible version
//// exists).

import albedo_ext_mcp/preparation
import albedo_sdk/mcp_check
import gleam/dynamic
import gleam/list

pub fn an_unavailable_server_is_warned_about_with_why_test() -> Nil {
  let versions =
    "the MCP server refused every protocol albedo speaks with it; it lists 2027-01-01"
  let exited = "the MCP server exited with status 1"
  let described =
    preparation.describe(
      [],
      [
        #(
          "refuser",
          dynamic.nil(),
          preparation.Unavailable(mcp_check.Failure(
            mcp_check.Incompatible,
            versions,
          )),
        ),
        #(
          "down",
          dynamic.nil(),
          preparation.Unavailable(mcp_check.Failure(
            mcp_check.Unreachable,
            exited,
          )),
        ),
        #("locked", dynamic.nil(), preparation.NeedsSignIn("sign in")),
      ],
      "mcp",
    )
  assert list.map(described.unavailable, preparation.unavailable_warning)
    == [
      "MCP server 'refuser' is unavailable ("
        <> versions
        <> "); its tools join the session once it connects",
      "MCP server 'down' is unavailable ("
        <> exited
        <> "); its tools join the session once it connects",
    ]
}
