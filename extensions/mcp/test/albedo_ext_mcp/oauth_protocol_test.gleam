//// Which protected resource a server URL belongs to: its query aside, the
//// URL is the resource or lies under its path, and a look-alike host or
//// sibling path is another resource.

import albedo_ext_mcp/oauth_protocol
import albedo_property
import qcheck

fn within(server: String, resource: String) -> Bool {
  let assert Ok(server) = oauth_protocol.canonical(server)
  let assert Ok(resource) = oauth_protocol.canonical(resource)
  oauth_protocol.within(server, resource)
}

fn query_generator() -> qcheck.Generator(String) {
  qcheck.from_generators(qcheck.return("writes=none"), [
    qcheck.return("a=1&b=2"),
    qcheck.return("next=/mcp/"),
    qcheck.return("u=https://other.example/mcp"),
    qcheck.return(""),
  ])
}

pub fn a_server_urls_query_does_not_change_its_resource_test() -> Nil {
  let resource = "https://mcp.example/mcp"
  use query <- albedo_property.run(20, query_generator())
  assert within(resource <> "?" <> query, resource)
  assert within(resource <> "/?" <> query, resource)
  assert within(resource <> "/v2?" <> query, resource)
  assert within("HTTPS://MCP.Example/mcp?" <> query, resource)
  assert !within("https://mcp.example/mcpx?" <> query, resource)
  assert !within("https://mcp.example/?" <> query, resource)
  assert !within("https://mcp.example.evil.example/mcp?" <> query, resource)
  assert !within("https://other.example/?" <> query <> "/mcp", resource)
}

pub fn a_resource_with_a_query_covers_only_that_query_test() -> Nil {
  let resource = "https://mcp.example/mcp?tenant=a"
  assert within(resource, resource)
  assert !within("https://mcp.example/mcp?tenant=b", resource)
  assert !within("https://mcp.example/mcp", resource)
  assert !within("https://mcp.example/mcp/v2?tenant=a", resource)
}

pub fn resource_metadata_is_asked_for_with_the_query_first_test() -> Nil {
  let root = "https://mcp.example/.well-known/oauth-protected-resource"
  assert oauth_protocol.resource_metadata_locations(
      "https://mcp.example/mcp?tenant=a",
    )
    == Ok([root <> "/mcp?tenant=a", root <> "/mcp", root])
  assert oauth_protocol.resource_metadata_locations("https://mcp.example/mcp/")
    == Ok([root <> "/mcp", root])
  assert oauth_protocol.resource_metadata_locations("https://mcp.example?a=1")
    == Ok([root <> "?a=1", root])
  assert oauth_protocol.resource_metadata_locations("https://mcp.example")
    == Ok([root])
  assert oauth_protocol.resource_metadata_locations("mcp.example/mcp")
    == Error(Nil)
}
