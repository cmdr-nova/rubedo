// MCP URL validation blocks embedded credentials and unsupported schemes even on trusted networks,
// server fingerprinting ignores volatile fields and rejects non-object inputs,
// and the `oauth` setting controls validation and HTTP transport auth.
import albedo_bytes/term
import albedo_ext_mcp/client
import albedo_ext_mcp/servers
import albedo_property
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/option.{None, Some}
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

fn non_bool_generator() -> qcheck.Generator(Dynamic) {
  qcheck.from_generators(qcheck.return(dynamic.string("false")), [
    qcheck.return(dynamic.string("true")),
    qcheck.return(dynamic.int(0)),
    qcheck.return(dynamic.int(1)),
    qcheck.return(term.json_null()),
    qcheck.return(dynamic.list([dynamic.bool(False)])),
    qcheck.return(obj([#("oauth", dynamic.bool(False))])),
  ])
}

pub fn oauth_validation_and_transport_auth_test() -> Nil {
  let empty = obj([])
  let http_default =
    obj([
      #("type", dynamic.string("http")),
      #("url", dynamic.string("https://mcp.example/mcp")),
    ])
  let http_on =
    obj([
      #("type", dynamic.string("http")),
      #("url", dynamic.string("https://mcp.example/mcp")),
      #("oauth", dynamic.bool(True)),
    ])
  let http_off =
    obj([
      #("type", dynamic.string("http")),
      #("url", dynamic.string("https://mcp.example/mcp")),
      #("oauth", dynamic.bool(False)),
    ])
  let stdio_default =
    obj([
      #("type", dynamic.string("stdio")),
      #("command", dynamic.string("mcp-server")),
    ])
  let stdio_on =
    obj([
      #("type", dynamic.string("stdio")),
      #("command", dynamic.string("mcp-server")),
      #("oauth", dynamic.bool(True)),
    ])
  let stdio_off =
    obj([
      #("type", dynamic.string("stdio")),
      #("command", dynamic.string("mcp-server")),
      #("oauth", dynamic.bool(False)),
    ])

  assert servers.validate_settings("web", Some(http_default), empty) == Ok(Nil)
  assert servers.validate_settings("web", Some(http_on), empty) == Ok(Nil)
  assert servers.validate_settings("web", Some(http_off), empty) == Ok(Nil)
  assert servers.validate_settings("local", Some(stdio_default), empty)
    == Ok(Nil)
  assert servers.validate_settings("local", Some(stdio_on), empty) == Ok(Nil)
  let assert Error(_) =
    servers.validate_settings("local", Some(stdio_off), empty)

  let assert Ok(client.Http("https://mcp.example/mcp", [], Some(_))) =
    servers.transport("web", http_default, empty)
  let assert Ok(client.Http("https://mcp.example/mcp", [], Some(_))) =
    servers.transport("web", http_on, empty)
  let assert Ok(client.Http("https://mcp.example/mcp", [], None)) =
    servers.transport("web", http_off, empty)

  use bad <- albedo_property.run(20, non_bool_generator())
  let bad_http =
    obj([
      #("type", dynamic.string("http")),
      #("url", dynamic.string("https://mcp.example/mcp")),
      #("oauth", bad),
    ])
  let bad_stdio =
    obj([
      #("type", dynamic.string("stdio")),
      #("command", dynamic.string("mcp-server")),
      #("oauth", bad),
    ])
  let assert Error(_) = servers.validate_settings("web", Some(bad_http), empty)
  let assert Error(_) =
    servers.validate_settings("local", Some(bad_stdio), empty)
  Nil
}
