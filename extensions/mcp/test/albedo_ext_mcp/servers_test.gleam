// MCP URL validation blocks embedded credentials and unsupported schemes even on trusted networks,
// and server fingerprinting ignores volatile fields and rejects non-object inputs.
import albedo_ext_mcp/servers
import albedo_property
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleeunit/should
import qcheck

fn allowed(url: String) -> Bool {
  servers.url_allowed(url)
}

pub fn mcp_http_trusted_network_test() -> Nil {
  allowed("http://100.64.0.19:8787/mcp") |> should.be_true
  allowed("http://nas.lan:8787/mcp") |> should.be_true
  allowed("https://mcp.example.com/mcp") |> should.be_true
  allowed("http://127.0.0.1:8787/mcp") |> should.be_true
}

pub fn mcp_url_rejects_embedded_credentials_and_invalid_schemes_test() -> Nil {
  allowed("http://user:secret@nas.lan/mcp") |> should.be_false
  allowed("http://nas.lan/mcp#fragment") |> should.be_false
  allowed("file:///tmp/server") |> should.be_false
  allowed("http:///missing-host") |> should.be_false
}

fn obj(fields: List(#(String, Dynamic))) -> Dynamic {
  fields
  |> list.map(fn(entry) { #(dynamic.string(entry.0), entry.1) })
  |> dynamic.properties
}

fn non_object_generator() -> qcheck.Generator(Dynamic) {
  qcheck.from_generators(qcheck.return(dynamic.string("not-a-map")), [
    qcheck.return(dynamic.int(7)),
    qcheck.return(dynamic.bool(False)),
    qcheck.return(dynamic.nil()),
    qcheck.return(dynamic.list([dynamic.string("item")])),
  ])
}

pub fn fingerprint_ignores_volatile_fields_and_rejects_non_objects_test() -> Nil {
  let base_config =
    obj([
      #("type", dynamic.string("http")),
      #("url", dynamic.string("https://mcp.example/mcp")),
    ])
  let with_tools =
    obj([
      #("type", dynamic.string("http")),
      #("url", dynamic.string("https://mcp.example/mcp")),
      #("tools", dynamic.list([dynamic.string("a")])),
    ])
  let base_secrets = obj([#("bearerToken", dynamic.string("tok"))])
  let with_oauth =
    obj([
      #("bearerToken", dynamic.string("tok")),
      #("oauth", obj([#("access", dynamic.string("fresh"))])),
    ])

  let assert Ok(fp) = servers.fingerprint(base_config, base_secrets)
  assert servers.fingerprint(with_tools, with_oauth) == Ok(fp)
  let changed =
    obj([
      #("type", dynamic.string("http")),
      #("url", dynamic.string("https://mcp.example/other")),
    ])
  let assert Ok(other_fp) = servers.fingerprint(changed, base_secrets)
  assert other_fp != fp

  use bad <- albedo_property.run(20, non_object_generator())
  assert servers.fingerprint(bad, base_secrets)
    == Error("MCP server entry must be an object")
  assert servers.fingerprint(base_config, bad)
    == Error("MCP server entry must be an object")
  assert servers.fingerprint(bad, bad)
    == Error("MCP server entry must be an object")
}
