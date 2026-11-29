//// Both local transports feed one framing state machine: a real stdio
//// program answers the handshake and a request over its port, as the socket
//// test's server does over a socket.

import albedo_ext_mcp/client
import albedo_ports
import albedo_ports/subprocess
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/string
import gleeunit/should

const startup_ms = 5000

const call_ms = 5000

pub fn stdio_transport_completes_the_handshake_and_answers_a_request_test() -> Nil {
  let assert Ok(python) = albedo_ports.find_executable("python3")
  let assert Ok(connection) =
    client.start(
      client.Stdio(
        python,
        ["-c", server()],
        subprocess.exact_environment([], ["PATH", "HOME", "TMPDIR"]),
      ),
      startup_ms,
      process.self(),
    )
  client.modern(connection) |> should.be_false

  let assert Ok(page) = client.request(connection, "tools/list", "{}", call_ms)
  let assert Ok(names) =
    decode.run(
      page,
      decode.at(["tools"], decode.list(decode.at(["name"], decode.string))),
    )
  names |> should.equal(["echo"])
  client.close(connection)
  await_end(client.pid(connection))
}

/// Waits for the client to end, so a test leaves nothing running.
fn await_end(pid: process.Pid) -> Nil {
  let monitor = process.monitor(pid)
  let _ =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(2000)
  Nil
}

/// A 2025-11-25 server: it refuses the probe, opens with `initialize`, and
/// answers `tools/list`, one JSON frame per line.
fn server() -> String {
  [
    "import json, sys",
    "def send(o):",
    "    sys.stdout.write(json.dumps(o) + '\\n')",
    "    sys.stdout.flush()",
    "for line in sys.stdin:",
    "    m = json.loads(line)",
    "    i = m.get('id')",
    "    method = m.get('method')",
    "    if method == 'server/discover':",
    "        send({'jsonrpc': '2.0', 'id': i, 'error': {'code': -32601, 'message': 'Method not found'}})",
    "    elif method == 'initialize':",
    "        send({'jsonrpc': '2.0', 'id': i, 'result': {'protocolVersion': '2025-11-25', 'capabilities': {}, 'serverInfo': {'name': 'fake', 'version': '1'}}})",
    "    elif method == 'tools/list':",
    "        send({'jsonrpc': '2.0', 'id': i, 'result': {'tools': [{'name': 'echo', 'inputSchema': {'type': 'object'}}]}})",
  ]
  |> string.join("\n")
}
