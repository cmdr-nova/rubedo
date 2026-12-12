//// Discovery's failure reaches the dial: a server that opens and then
//// refuses a list for want of a sign-in, an optional one included, is
//// refused as SignIn, so the first dial asks for one, and any other failed
//// list is Unreachable.
//// Only the streamable HTTP client turns a 401 into a sign-in, so a loopback
//// Python server plays the MCP server.

import albedo_bytes/ids
import albedo_env
import albedo_ext_mcp/client
import albedo_ext_mcp/endpoint
import albedo_ext_mcp/oauth
import albedo_file
import albedo_ports
import albedo_protect
import gleam/bit_array
import gleam/dynamic
import gleam/erlang/port.{type Port}
import gleam/erlang/process
import gleam/json
import gleam/option.{None, Some}
import gleam/string

pub fn a_list_refused_for_want_of_a_sign_in_asks_for_one_test() -> Nil {
  assert discover("unauthorized")
    == Error(endpoint.SignIn("the server asks you to sign in"))
  assert discover("prompts")
    == Error(endpoint.SignIn("the server asks you to sign in"))
  assert discover("malformed") == Error(endpoint.Unreachable)
}

/// A server that names no protocol version albedo speaks is refused with
/// the versions it named, which the session's warning repeats (2026-07-28
/// basic/versioning: surface an error when no compatible version exists).
pub fn a_server_with_no_version_of_ours_is_refused_naming_them_test() -> Nil {
  let #(server, url) = fake("versions")
  let config =
    dynamic.properties([
      #(dynamic.string("type"), dynamic.string("http")),
      #(dynamic.string("url"), dynamic.string(url)),
      #(dynamic.string("oauth"), dynamic.bool(False)),
    ])
  let opened =
    endpoint.open(
      "fake",
      config,
      dynamic.properties([]),
      endpoint.Owner(process.self()),
      None,
    )
  albedo_ports.close(server)
  assert opened
    == Error(endpoint.Incompatible(
      "the MCP server refused every protocol albedo speaks with it; it lists 2027-01-01",
    ))
}

/// Opens the fake in `mode` as a 2026-07-28 server and discovers it, signing
/// in through `oauth.auth` in a home that configures it with no sign-in yet.
fn discover(mode: String) -> Result(endpoint.Catalogue, endpoint.Refusal) {
  let #(server, url) = fake(mode)
  use home <- with_home(url)
  let auth = oauth.auth(home, "fake", url)
  let assert Ok(connection) =
    client.start(client.Http(url, [], Some(auth)), 5000, process.self())
  let opened =
    endpoint.Endpoint("fake", connection, 5000, dynamic.properties([]))
  let found = endpoint.discover(opened)
  endpoint.close(opened)
  albedo_ports.close(server)
  found
}

/// Runs `body` in a fresh home that configures `fake` at `url`, removed
/// afterwards.
fn with_home(url: String, body: fn(String) -> a) -> a {
  let tmp = albedo_env.lookup("TMPDIR") |> option.unwrap("/tmp")
  let home = albedo_file.join(tmp, "mcp_discovery_" <> ids.random_hex(8))
  let assert Ok(Nil) = albedo_file.make_directory(home)
  let fake =
    json.object([#("type", json.string("http")), #("url", json.string(url))])
  let servers = json.object([#("servers", json.object([#("fake", fake)]))])
  let assert Ok(Nil) =
    albedo_file.write_private(
      albedo_file.join(home, "extensions.json"),
      bit_array.from_string(json.to_string(json.object([#("mcp", servers)]))),
    )
  albedo_protect.finally(fn() { body(home) }, fn() {
    let _ = albedo_file.delete_tree(home)
    Nil
  })
}

/// The fake in `mode`, and its URL.
fn fake(mode: String) -> #(Port, String) {
  let assert Ok(python) = albedo_ports.find_executable("python3")
  let server =
    albedo_ports.open(python, [
      albedo_ports.Args(["-u", "-c", script(), mode]),
      albedo_ports.Line(4096),
      albedo_ports.UseStdio,
      albedo_ports.Binary,
      albedo_ports.ExitStatus,
      albedo_ports.Hide,
    ])
  #(server, "http://127.0.0.1:" <> read_line(server) <> "/mcp")
}

fn read_line(server: Port) -> String {
  case albedo_ports.next(server, 20_000) {
    Ok(albedo_ports.LineData(bytes, True)) -> {
      let assert Ok(text) = bit_array.to_string(bytes)
      text
    }
    other ->
      panic as { "the fake MCP server did not start: " <> string.inspect(other) }
  }
}

/// A streamable HTTP server that answers `server/discover` as a 2026-07-28
/// server and every other request as its mode says: "unauthorized" with
/// 401, "prompts" with 401 from a server that offers only prompts,
/// "malformed" with a tool that is not an object; "versions" refuses
/// `server/discover` itself, listing only 2027-01-01. It prints its port,
/// then serves until its stdin ends.
fn script() -> String {
  [
    "import json, sys, threading",
    "from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer",
    "mode = sys.argv[1]",
    "class Handler(BaseHTTPRequestHandler):",
    "    def log_message(self, *args):",
    "        pass",
    "    def answer(self, status, body=b'', challenge=None):",
    "        self.send_response(status)",
    "        self.send_header('content-type', 'application/json')",
    "        if challenge:",
    "            self.send_header('www-authenticate', challenge)",
    "        self.send_header('content-length', str(len(body)))",
    "        self.end_headers()",
    "        self.wfile.write(body)",
    "    def do_GET(self):",
    "        self.answer(405)",
    "    do_DELETE = do_GET",
    "    def do_POST(self):",
    "        message = json.loads(self.rfile.read(int(self.headers['content-length'])))",
    "        if 'id' not in message:",
    "            return self.answer(202)",
    "        if mode == 'versions':",
    "            error = {'code': -32022, 'message': 'Unsupported protocol version', 'data': {'supported': ['2027-01-01']}}",
    "            return self.answer(400, json.dumps({'jsonrpc': '2.0', 'id': message['id'], 'error': error}).encode())",
    "        if message.get('method') == 'server/discover':",
    "            offered = 'prompts' if mode == 'prompts' else 'tools'",
    "            result = {'resultType': 'complete', 'supportedVersions': ['2026-07-28'], 'capabilities': {offered: {}}, 'serverInfo': {'name': 'fake', 'version': '1'}}",
    "        elif mode in ('unauthorized', 'prompts'):",
    "            return self.answer(401, challenge='Bearer')",
    "        else:",
    "            result = {'resultType': 'complete', 'tools': [1]}",
    "        self.answer(200, json.dumps({'jsonrpc': '2.0', 'id': message['id'], 'result': result}).encode())",
    "server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)",
    "threading.Thread(target=server.serve_forever, daemon=True).start()",
    "print(server.server_address[1], flush=True)",
    "sys.stdin.read()",
  ]
  |> string.join("\n")
}
