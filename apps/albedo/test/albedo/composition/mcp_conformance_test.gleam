//// The MCP client speaks streamable HTTP as each kind of server expects:
//// a 2025-06-18 server with a session and a GET stream, one that refuses
//// GET, and a stateless 2026-07-28 server. Each case runs the real client
//// against `e2e/fake_mcp_http_server.py`, one fake process per case, and
//// checks what the client did against the fake's log of every request.
////
//// Defects: a missing or wrong header (session id, protocol version, the
//// configured headers, `Mcp-Method`/`Mcp-Name`/`Mcp-Param-*`, `_meta`); a
//// handshake a stateless server never asked for, or none for a session
//// server; a page lost; a server request during a call left unanswered; a
//// timed-out call not cancelled, or one that poisons the next; a ping or
//// a list change on the stream not answered or not reported; a dropped
//// call stream not resumed from its last event id; a GET retried against
//// a server that refused it; a session not deleted on close. These
//// replaced e2e/mcp_http_test.py, which reached the same client through a
//// daemon, a model turn and a kernel cell; the daemon's own MCP wiring
//// stays in mcp_test.py.

import albedo_ext_mcp/client
import albedo_ports
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Subject}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const session = "fake-session-1"

const modern = "2026-07-28"

type Fake {
  Fake(port: Port, url: String)
}

fn fake(flags: List(String)) -> Fake {
  let assert Ok(python) = albedo_ports.find_executable("python3")
  let port =
    albedo_ports.open(python, [
      albedo_ports.Args(["-u", "../../e2e/fake_mcp_http_server.py", ..flags]),
      albedo_ports.Line(16_777_216),
      albedo_ports.UseStdio,
      albedo_ports.Binary,
      albedo_ports.ExitStatus,
      albedo_ports.Hide,
    ])
  let assert Ok(url) = json.parse(read_line(port, <<>>), decode.string)
  Fake(port, url)
}

fn read_line(port: Port, held: BitArray) -> String {
  case albedo_ports.next(port, 20_000) {
    Ok(albedo_ports.LineData(bytes, True)) -> {
      let assert Ok(text) = bit_array.to_string(<<held:bits, bytes:bits>>)
      text
    }
    Ok(albedo_ports.LineData(bytes, False)) ->
      read_line(port, <<held:bits, bytes:bits>>)
    Ok(albedo_ports.Exited(status)) ->
      panic as { "the fake MCP server exited: " <> string.inspect(status) }
    _ -> panic as "the fake MCP server did not answer"
  }
}

/// One command to the fake, and its answer.
fn ask(fake: Fake, command: json.Json) -> Dynamic {
  albedo_ports.command(fake.port, <<json.to_string(command):utf8, "\n">>)
  let assert Ok(answer) = json.parse(read_line(fake.port, <<>>), decode.dynamic)
  answer
}

fn stop(fake: Fake) -> Nil {
  albedo_ports.close(fake.port)
}

/// One request the fake received.
type Seen {
  Seen(
    verb: String,
    session: Option(String),
    version: Option(String),
    token: Option(String),
    literal: Option(String),
    method_header: Option(String),
    name_header: Option(String),
    param_header: Option(String),
    last_event: Option(String),
    message: Option(Dynamic),
  )
}

fn seen(fake: Fake) -> List(Seen) {
  let text = fn(key) {
    decode.optional_field(key, None, decode.optional(decode.string), fn(value) {
      decode.success(value)
    })
  }
  let entry = {
    use verb <- decode.field("verb", decode.string)
    use session <- decode.then(text("session"))
    use version <- decode.then(text("version"))
    use token <- decode.then(text("token"))
    use literal <- decode.then(text("literal"))
    use method <- decode.then(text("method"))
    use name <- decode.then(text("name"))
    use param <- decode.then(text("param"))
    use last <- decode.then(text("last_event"))
    use message <- decode.field("message", decode.optional(decode.dynamic))
    decode.success(Seen(
      verb,
      session,
      version,
      token,
      literal,
      method,
      name,
      param,
      last,
      message,
    ))
  }
  let assert Ok(all) =
    decode.run(
      ask(fake, json.object([#("seen", json.null())])),
      decode.list(entry),
    )
  all
}

fn posts(fake: Fake) -> List(Seen) {
  list.filter(seen(fake), fn(entry) { entry.verb == "POST" })
}

fn method(entry: Seen) -> String {
  case entry.message {
    Some(message) ->
      decode.run(message, decode.at(["method"], decode.string))
      |> option.from_result
      |> option.unwrap("")
    None -> ""
  }
}

fn transport(fake: Fake) -> client.Transport {
  client.Http(
    fake.url,
    [#("x-fake-token", "stored-token"), #("x-fake-literal", "configured")],
    None,
  )
}

fn open(fake: Fake) -> client.Client {
  let assert Ok(opened) = client.start(transport(fake), 10_000, process.self())
  opened
}

fn tool_names(opened: client.Client) -> List(String) {
  let assert Ok(tools) = client.list(opened, "tools/list", "tools", 5000)
  list.map(tools, fn(tool) {
    let assert Ok(name) = decode.run(tool, decode.at(["name"], decode.string))
    name
  })
}

/// Call echo with `message`; what the fake echoed back.
fn call_echo(
  opened: client.Client,
  message: String,
  headers: List(#(String, String)),
  timeout: Int,
) -> Result(Dynamic, client.Failure) {
  let params =
    json.object([
      #("name", json.string("echo")),
      #("arguments", json.object([#("message", json.string(message))])),
    ])
    |> json.to_string
  case client.request_with(opened, "tools/call", params, headers, timeout) {
    Error(failure) -> Error(failure)
    Ok(result) -> {
      let assert Ok(text) =
        decode.run(
          result,
          decode.at(
            ["content"],
            decode.at([0], decode.at(["text"], decode.string)),
          ),
        )
      let assert Ok(echoed) = json.parse(text, decode.dynamic)
      Ok(echoed)
    }
  }
}

fn field(value: Dynamic, key: String, decoder: decode.Decoder(a)) -> a {
  let assert Ok(found) = decode.run(value, decode.at([key], decoder))
  found
}

fn await(check: fn() -> Bool, what: String, remaining: Int) -> Nil {
  case check(), remaining > 0 {
    True, _ -> Nil
    False, True -> {
      process.sleep(20)
      await(check, what, remaining - 20)
    }
    False, False -> panic as what
  }
}

pub fn a_session_server_is_opened_paged_and_closed_with_its_headers_test() -> Nil {
  let fake = fake([])
  let opened = open(fake)
  assert tool_names(opened) == ["echo", "shout"]
  // The server asks for roots during the call; the client has none to give.
  let assert Ok(echoed) = call_echo(opened, "hi", [], 5000)
  assert field(echoed, "echoed", decode.string) == "hi"
  assert field(echoed, "roots", decode.int) == -32_601
  let sent = posts(fake)
  // The discovery probe is refused as session servers refuse a request
  // before initialize, so the client falls back to the handshake.
  let assert [discover, initialize, initialized, ..rest] = sent
  assert list.map([discover, initialize, initialized], method)
    == ["server/discover", "initialize", "notifications/initialized"]
  assert discover.version == Some(modern)
  assert initialize.session == None
  list.each(sent, fn(entry) {
    assert entry.token == Some("stored-token")
    assert entry.literal == Some("configured")
  })
  list.each([initialized, ..rest], fn(entry) {
    assert entry.session == Some(session)
    assert entry.version == Some("2025-06-18")
  })
  await(
    fn() { list.any(seen(fake), fn(entry) { entry.verb == "GET" }) },
    "the GET stream never opened",
    10_000,
  )
  let assert Ok(get) = list.find(seen(fake), fn(entry) { entry.verb == "GET" })
  assert get.session == Some(session)
  client.close(opened)
  await(
    fn() { list.any(seen(fake), fn(entry) { entry.verb == "DELETE" }) },
    "closing never ended the session",
    10_000,
  )
  let assert Ok(delete) =
    list.find(seen(fake), fn(entry) { entry.verb == "DELETE" })
  assert delete.session == Some(session)
  stop(fake)
}

pub fn a_timed_out_call_is_cancelled_and_the_next_one_works_test() -> Nil {
  let fake = fake([])
  let opened = open(fake)
  assert call_echo(opened, "hang", [], 1000) == Error(client.Timeout)
  let calls =
    posts(fake)
    |> list.filter(fn(entry) { method(entry) == "tools/call" })
    |> list.filter_map(fn(entry) {
      option.to_result(entry.message, Nil)
      |> result.try(fn(message) {
        decode.run(message, decode.at(["id"], decode.dynamic))
        |> result.replace_error(Nil)
      })
    })
  let cancelled = fn() {
    posts(fake)
    |> list.filter(fn(entry) { method(entry) == "notifications/cancelled" })
    |> list.filter_map(fn(entry) {
      option.to_result(entry.message, Nil)
      |> result.try(fn(message) {
        decode.run(message, decode.at(["params", "requestId"], decode.dynamic))
        |> result.replace_error(Nil)
      })
    })
  }
  // The cancellation is sent as the call gives up; it may land just after.
  await(
    fn() { cancelled() != [] },
    "the timed-out call was not cancelled",
    5000,
  )
  assert cancelled() == calls
  let assert Ok(echoed) = call_echo(opened, "again", [], 5000)
  assert field(echoed, "echoed", decode.string) == "again"
  client.close(opened)
  stop(fake)
}

fn watched(opened: client.Client) -> Subject(Nil) {
  let changed = process.new_subject()
  client.on_change(opened, fn() { process.send(changed, Nil) })
  changed
}

fn list_changed() -> json.Json {
  json.object([
    #("jsonrpc", json.string("2.0")),
    #("method", json.string("notifications/tools/list_changed")),
  ])
}

pub fn the_get_stream_answers_a_ping_and_reports_a_list_change_test() -> Nil {
  let fake = fake([])
  let opened = open(fake)
  let changed = watched(opened)
  let assert Ok(True) =
    decode.run(ask(fake, json.object([#("streams", json.null())])), decode.bool)
  let _ =
    ask(
      fake,
      json.object([
        #(
          "push",
          json.object([
            #("jsonrpc", json.string("2.0")),
            #("id", json.string("ping-1")),
            #("method", json.string("ping")),
          ]),
        ),
      ]),
    )
  let answer = ask(fake, json.object([#("answer", json.string("ping-1"))]))
  assert decode.run(
      answer,
      decode.at(["result"], decode.dict(decode.string, decode.dynamic)),
    )
    |> result.replace_error(Nil)
    |> result.map(dict_size)
    == Ok(0)
  let _ = ask(fake, json.object([#("push", list_changed())]))
  let assert Ok(Nil) = process.receive(changed, 10_000)
  client.close(opened)
  stop(fake)
}

@external(erlang, "maps", "size")
fn dict_size(value: a) -> Int

pub fn a_dropped_call_stream_resumes_from_its_last_event_test() -> Nil {
  let fake = fake([])
  let opened = open(fake)
  let assert Ok(echoed) = call_echo(opened, "drop", [], 10_000)
  assert field(echoed, "echoed", decode.string) == "drop"
  let assert [call] =
    posts(fake) |> list.filter(fn(entry) { method(entry) == "tools/call" })
  let assert Some(message) = call.message
  let id = field(message, "id", decode.dynamic)
  let resumed =
    seen(fake)
    |> list.filter(fn(entry) { entry.verb == "GET" && entry.last_event != None })
  let assert [resume] = resumed
  assert resume.last_event == Some("call-" <> json_id(id) <> "-2")
  assert resume.session == Some(session)
  client.close(opened)
  stop(fake)
}

/// A JSON-RPC id as the fake formats it into an event id.
fn json_id(id: Dynamic) -> String {
  case decode.run(id, decode.int) {
    Ok(n) -> string.inspect(n)
    Error(_) -> {
      let assert Ok(text) = decode.run(id, decode.string)
      text
    }
  }
}

pub fn a_server_that_refuses_get_is_not_asked_again_test() -> Nil {
  let fake = fake(["--no-get"])
  let opened = open(fake)
  let assert Ok(_) = call_echo(opened, "hi", [], 5000)
  await(
    fn() { list.any(seen(fake), fn(entry) { entry.verb == "GET" }) },
    "the GET stream was never tried",
    10_000,
  )
  // A refused stream is given up for good, not retried on a timer.
  process.sleep(1500)
  let assert Ok(_) = call_echo(opened, "again", [], 5000)
  assert list.count(seen(fake), fn(entry) { entry.verb == "GET" }) == 1
  client.close(opened)
  stop(fake)
}

pub fn a_stateless_server_is_spoken_to_without_a_handshake_test() -> Nil {
  let fake = fake(["--modern"])
  let opened = open(fake)
  let changed = watched(opened)
  assert tool_names(opened) == ["echo", "shout"]
  // A 2026-07-28 server checks the mirrored argument header on every call.
  let assert Ok(echoed) =
    call_echo(opened, "hi", [#("Mcp-Param-Message", "hi")], 5000)
  assert field(echoed, "echoed", decode.string) == "hi"
  let sent = posts(fake)
  let methods = list.map(sent, method)
  let assert ["server/discover", ..] = methods
  assert !list.contains(methods, "initialize")
  list.each(sent, fn(entry) {
    assert entry.session == None
    assert entry.version == Some(modern)
    assert entry.method_header == Some(method(entry))
    let assert Some(message) = entry.message
    let meta = field(message, "params", decode.at(["_meta"], decode.dynamic))
    assert field(meta, "io.modelcontextprotocol/protocolVersion", decode.string)
      == modern
    assert field(
        meta,
        "io.modelcontextprotocol/clientCapabilities",
        decode.dict(decode.string, decode.dynamic),
      )
      |> dict_size
      == 0
  })
  let assert Ok(call) =
    list.find(sent, fn(entry) { method(entry) == "tools/call" })
  assert #(call.name_header, call.param_header) == #(Some("echo"), Some("hi"))
  await(
    fn() {
      list.any(posts(fake), fn(entry) {
        method(entry) == "subscriptions/listen"
      })
    },
    "the subscription never opened",
    10_000,
  )
  assert !list.any(seen(fake), fn(entry) { entry.verb == "GET" })
  let assert Ok(True) =
    decode.run(ask(fake, json.object([#("streams", json.null())])), decode.bool)
  let _ = ask(fake, json.object([#("push", list_changed())]))
  let assert Ok(Nil) = process.receive(changed, 10_000)
  client.close(opened)
  stop(fake)
}

pub fn a_known_resource_is_read_from_a_stateless_server_test() -> Nil {
  let fake =
    fake([
      "--modern",
      "--tools",
      "[]",
      "--resources",
      "{\"docs://private/page\": \"unlisted HTTP resource\"}",
    ])
  let opened = open(fake)
  let assert Ok(read) =
    client.request_with(
      opened,
      "resources/read",
      "{\"uri\":\"docs://private/page\"}",
      [],
      5000,
    )
  let assert Ok(text) =
    decode.run(
      read,
      decode.at(
        ["contents"],
        decode.at([0], decode.at(["text"], decode.string)),
      ),
    )
  assert text == "unlisted HTTP resource"
  let assert [read_post] =
    posts(fake) |> list.filter(fn(entry) { method(entry) == "resources/read" })
  assert read_post.name_header == Some("docs://private/page")
  client.close(opened)
  stop(fake)
}
