//// Hard process death cannot execute callback cleanup; real socket ownership,
//// receive deadlines, responses split at every byte, connection reuse, and
//// certificate verification require native transport probes beyond daemon
//// output. Header probes also observe refusal before connection acquisition
//// and the exact signed bytes, which daemon output cannot establish.

import albedo/harness/extensions/mcp/http as mcp_http
import albedo/openai_api
import albedo/openai_api/refusal
import albedo/openai_api/route
import albedo/openai_api/stream as reducer
import albedo/openai_api/stream_http
import albedo/openai_api/transport
import albedo/openai_api/types
import gleam/bit_array
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/string_tree
import gleeunit/should

type Fixture

type Owner

type Mode {
  HeaderProbe
  CloseDelimited
  ChunkedTrickle
  ContentLength
  KeepAlive
  DropSecond
  SlowEnd
  LateEnd
  KeepaliveComments
  SilentHead
  SilentBody
  CloseAfterHeaders
}

@external(erlang, "albedo_openai_transport_test_server", "start")
fn start(mode: Mode) -> Fixture

@external(erlang, "albedo_openai_transport_test_server", "start_tls")
fn start_tls(mode: Mode) -> Fixture

@external(erlang, "albedo_openai_transport_test_server", "url")
fn url(fixture: Fixture) -> String

@external(erlang, "albedo_openai_transport_test_server", "trust")
fn trust(fixture: Fixture) -> Nil

@external(erlang, "albedo_openai_transport_test_server", "distrust")
fn distrust() -> Nil

@external(erlang, "albedo_openai_transport_test_server", "owner_after_headers")
fn owner_after_headers(fixture: Fixture) -> Owner

@external(erlang, "albedo_openai_transport_test_server", "kill_owner")
fn kill_owner(owner: Owner) -> Bool

@external(erlang, "albedo_openai_transport_test_server", "await_closed")
fn await_closed(fixture: Fixture) -> Bool

@external(erlang, "albedo_openai_transport_test_server", "stop")
fn stop(fixture: Fixture) -> Nil

// HeaderProbe leaves accept under explicit fixture control so unopened checks
// inspect the listener backlog after open returns, without an acceptor race.
@external(erlang, "albedo_openai_transport_test_server", "unopened")
fn unopened(fixture: Fixture) -> Bool

@external(erlang, "albedo_openai_transport_test_server", "await_headers")
fn await_headers(fixture: Fixture) -> String

@external(erlang, "albedo_openai_transport_test_server", "await_body")
fn await_body(fixture: Fixture) -> BitArray

@external(erlang, "albedo_openai_transport_test_server", "unzstd")
fn unzstd(bytes: BitArray) -> BitArray

@external(erlang, "albedo_openai_transport_test_server", "gunzip")
fn gunzip(bytes: BitArray) -> BitArray

@external(erlang, "albedo_openai_transport_test_server", "image_body")
fn image_body() -> string_tree.StringTree

// A stored image placeholder, `{albedo_image, Size, Read}`, which the
// transport reads only while sending.
type BodyPart {
  AlbedoImage(size: Int, read: fn() -> Result(BitArray, Nil))
}

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b

pub fn invalid_headers_are_refused_before_connecting_test() -> Nil {
  let invalid = [
    #("x-probe", "secret\rvalue"),
    #("x-probe", "secret\nvalue"),
    #("x-probe", "secret\r\nx-injected: yes"),
    #("x-\rprobe", "value"),
    #("x-\nprobe", "value"),
    #("x-first: ok\r\nx-injected", "value"),
    #("", "value"),
    #("x probe", "value"),
    #("x:probe", "value"),
  ]
  use header <- list.each(invalid)
  let fixture = start(HeaderProbe)
  transport.open(
    transport.options(),
    url(fixture),
    [header],
    string_tree.new(),
    1000,
  )
  |> should.equal(Error(transport.InvalidHeaders))
  unopened(fixture) |> should.be_true
  transport.open_method(
    transport.options(),
    "GET",
    url(fixture),
    [header],
    string_tree.new(),
    1000,
  )
  |> should.equal(Error(transport.InvalidHeaders))
  unopened(fixture) |> should.be_true
  stop(fixture)
}

pub fn valid_signed_headers_keep_their_bytes_test() -> Nil {
  use method <- list.each(["POST", "GET"])
  let fixture = start(HeaderProbe)
  let headers = [
    #("Host", "signed.example:8443"),
    #("X-Signed", "  a\tb  "),
    #("Authorization", "Fixture SignedHeaders=host;x-signed,Signature=dummy"),
    #("X-Empty", ""),
  ]
  let opened = case method {
    "POST" ->
      transport.open(
        transport.options(),
        url(fixture),
        headers,
        string_tree.new(),
        1000,
      )
    _ ->
      transport.open_method(
        transport.options(),
        method,
        url(fixture),
        headers,
        string_tree.new(),
        1000,
      )
  }
  let assert Ok(connection) = opened
  let captured = await_headers(fixture)
  list.each(headers, fn(header) {
    let #(name, value) = header
    string.contains(captured, "\r\n" <> name <> ": " <> value <> "\r\n")
    |> should.be_true
  })
  // A signed Host must also suppress the generated destination Host.
  string.split(string.lowercase(captured), "\r\nhost:")
  |> list.length
  |> should.equal(2)
  transport.close(connection)
  stop(fixture)
}

pub fn a_body_asked_for_compression_is_compressed_unless_it_carries_images_test() -> Nil {
  use #(compressed, encoding, decompress) <- list.each([
    #(transport.zstd, "zstd", unzstd),
    #(transport.gzip, "gzip", gunzip),
  ])
  let text = string.repeat("{\"role\":\"user\",\"content\":\"hello\"},", 200)
  let body = compressed(string_tree.from_string(text))
  let fixture = start(HeaderProbe)
  let assert Ok(connection) =
    transport.open(transport.options(), url(fixture), [], body, 1000)
  let head = await_headers(fixture)
  string.contains(head, "\r\ncontent-encoding: " <> encoding <> "\r\n")
  |> should.be_true
  transport.close(connection)
  stop(fixture)

  let fixture = start(ContentLength)
  let assert Ok(connection) =
    transport.open(transport.options(), url(fixture), [], body, 1000)
  let sent = await_body(fixture)
  { bit_array.byte_size(sent) < string.byte_size(text) } |> should.be_true
  decompress(sent) |> should.equal(<<text:utf8>>)
  transport.close(connection)
  stop(fixture)

  let fixture = start(HeaderProbe)
  let assert Ok(connection) =
    transport.open(
      transport.options(),
      url(fixture),
      [],
      compressed(image_body()),
      1000,
    )
  string.contains(await_headers(fixture), "content-encoding")
  |> should.be_false
  transport.close(connection)
  stop(fixture)
}

pub fn invalid_headers_are_nonretryable_for_streams_and_bodies_test() -> Nil {
  let fixture = start(HeaderProbe)
  let headers = [#("Authorization", "fixture-secret\r\nx-injected: yes")]
  let expected = Error(types.InvalidRequest("invalid HTTP headers"))
  openai_api.exchange(
    openai_api.Exchange(
      url(fixture),
      headers,
      string_tree.new(),
      timeout_ms: 1000,
      first_event_timeout_ms: None,
      max_event_bytes: 65_536,
      require_event_stream: True,
      refusal: refusal.openai,
    ),
    reducer.reducer(types.Responses),
    fn(_) { types.Continue },
  )
  |> should.equal(expected)
  stream_http.with_body(
    stream_http.Exchange(
      url(fixture),
      headers,
      string_tree.new(),
      1000,
      None,
      65_536,
      refusal: refusal.openai,
    ),
    65_536,
    True,
    fn(_) { types.Continue },
    fn(_) { Ok(Nil) },
  )
  |> should.equal(Error(types.InvalidRequest("invalid HTTP headers")))
  unopened(fixture) |> should.be_true
  stop(fixture)
  mcp_http.describe(transport.InvalidHeaders)
  |> should.equal("the MCP request headers are invalid")
}

pub fn close_delimited_transport_releases_owned_sockets_test() -> Nil {
  let killed = start(CloseDelimited)
  let owner = owner_after_headers(killed)
  kill_owner(owner) |> should.be_true
  await_closed(killed) |> should.be_true
  stop(killed)

  let idle = start(SilentHead)
  let assert Ok(connection) =
    transport.open(transport.options(), url(idle), [], string_tree.new(), 100)
  transport.receive(connection) |> should.equal(Error(transport.TimedOut))
  transport.close(connection)
  await_closed(idle) |> should.be_true
  stop(idle)
}

/// A server that buffers a whole tool call sends nothing while it generates
/// it; once the headers are in, the body is awaited past the open timeout.
pub fn a_silent_body_is_awaited_past_the_timeout_test() -> Nil {
  let fixture = start(SilentBody)
  let assert Ok(connection) =
    transport.open(
      transport.options(),
      url(fixture),
      [],
      string_tree.new(),
      500,
    )
  let assert Ok(transport.Headers(200, _, False)) =
    transport.receive(connection)
  body(connection, <<>>) |> should.equal(Ok(<<"hello world, all">>))
  transport.close(connection)
  stop(fixture)
}

pub fn plain_http_bodies_end_where_their_framing_says_test() -> Nil {
  use mode <- list.each([ChunkedTrickle, ContentLength])
  let fixture = start(mode)
  get(url(fixture)) |> should.equal(Ok(<<"hello world, all">>))
  stop(fixture)
}

/// The fixture closes its listener after one connection, so the second
/// request succeeds only on the connection the first one left open.
pub fn a_finished_response_leaves_its_connection_for_the_next_request_test() -> Nil {
  let fixture = start(KeepAlive)
  get(url(fixture)) |> should.equal(Ok(<<"hello world, all">>))
  get(url(fixture)) |> should.equal(Ok(<<"hello world, all">>))
  stop(fixture)
}

/// A kept connection is only reused on its own route: one that cannot reach
/// its proxy fails instead of going direct.
pub fn a_proxy_route_never_reuses_a_direct_connection_test() -> Nil {
  let fixture = start(KeepAlive)
  get(url(fixture)) |> should.equal(Ok(<<"hello world, all">>))
  let unreachable =
    transport.Options(
      ..transport.options(),
      route: route.Proxy(route.Socks5h, "127.0.0.1", 1),
    )
  transport.open(unreachable, url(fixture), [], string_tree.new(), 10_000)
  |> should.be_error
  get(url(fixture)) |> should.equal(Ok(<<"hello world, all">>))
  stop(fixture)
}

pub fn a_kept_connection_the_server_dropped_is_replaced_test() -> Nil {
  let fixture = start(DropSecond)
  get(url(fixture)) |> should.equal(Ok(<<"hello world, all">>))
  get(url(fixture)) |> should.equal(Ok(<<"hello world, all">>))
  stop(fixture)
}

/// A stream that has its last event returns before the chunked terminator,
/// which the fixture sends 10 ms later. A request sent at once waits for
/// that connection instead of opening one the fixture would refuse.
pub fn a_finished_exchange_keeps_its_connection_before_the_response_ends_test() -> Nil {
  let fixture = start(SlowEnd)
  first_chunk(url(fixture), Ok) |> should.equal(Ok(<<"hello world, all">>))
  first_chunk(url(fixture), Ok) |> should.equal(Ok(<<"hello world, all">>))
  stop(fixture)
}

/// The same request, with the terminator arriving past the pool's wait for
/// it: the retry reuses the connection once the response has ended.
pub fn a_connection_that_ends_after_the_wait_is_still_reused_test() -> Nil {
  let fixture = start(LateEnd)
  first_chunk(url(fixture), Ok) |> should.equal(Ok(<<"hello world, all">>))
  first_chunk(url(fixture), Ok) |> should.equal(Ok(<<"hello world, all">>))
  stop(fixture)
}

pub fn a_failed_exchange_closes_its_connection_test() -> Nil {
  let fixture = start(SlowEnd)
  first_chunk(url(fixture), fn(_) { Error(Nil) }) |> should.equal(Error(Nil))
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

/// A server that hangs up while the body is still going out fails the send
/// with its socket reason, which names the network fault for the caller.
pub fn a_failed_body_send_reports_the_socket_reason_test() -> Nil {
  let fixture = start(CloseAfterHeaders)
  // Each stored image is its own send, and together they far exceed what
  // loopback buffers hold, so a send after the hang-up fails.
  let payload = bit_array.from_string(string.repeat("x", 1_048_576))
  let body =
    coerce(list.repeat(AlbedoImage(1_048_576, fn() { Ok(payload) }), 64))
  let assert Error(transport.TransportError(reason)) =
    transport.open(transport.options(), url(fixture), [], body, 10_000)
  stop(fixture)
  assert string.starts_with(reason, "request failed: ")
}

pub fn https_verifies_the_server_certificate_test() -> Nil {
  let untrusted = start_tls(KeepAlive)
  let assert Error(transport.TransportError(reason)) =
    transport.open(
      transport.options(),
      url(untrusted),
      [],
      string_tree.new(),
      10_000,
    )
  string.contains(reason, "Unknown CA") |> should.be_true
  stop(untrusted)

  let trusted = start_tls(KeepAlive)
  trust(trusted)
  let first = get(url(trusted))
  let second = get(url(trusted))
  distrust()
  stop(trusted)
  first |> should.equal(Ok(<<"hello world, all">>))
  second |> should.equal(Ok(<<"hello world, all">>))
}

/// Keepalive comments carry no event, so they hold off the idle budget but
/// not the first-event deadline.
pub fn the_first_event_deadline_outlasts_keepalives_test() -> Nil {
  let fixture = start(KeepaliveComments)
  openai_api.exchange(
    openai_api.Exchange(
      url(fixture),
      [],
      string_tree.new(),
      timeout_ms: 2000,
      first_event_timeout_ms: Some(300),
      max_event_bytes: 65_536,
      require_event_stream: True,
      refusal: refusal.openai,
    ),
    reducer.reducer(types.Responses),
    fn(_) { types.Continue },
  )
  |> should.equal(Error(types.Timeout(types.AwaitingFirstEvent, 300)))
  stop(fixture)
}

/// One request read to its end and closed.
fn get(url: String) -> Result(BitArray, transport.Error) {
  let assert Ok(connection) = opened(url, 5)
  let read = {
    let assert Ok(transport.Headers(200, _, False)) =
      transport.receive(connection)
    body(connection, <<>>)
  }
  transport.close(connection)
  read
}

/// One request whose exchange ends after the first body chunk, as `finish`
/// says.
fn first_chunk(
  url: String,
  finish: fn(BitArray) -> Result(BitArray, Nil),
) -> Result(BitArray, Nil) {
  let assert Ok(connection) = opened(url, 5)
  use <- transport.with_connection(connection)
  let assert Ok(transport.Headers(200, _, False)) =
    transport.receive(connection)
  let assert Ok(transport.Data(bytes, False)) = transport.receive(connection)
  finish(bytes)
}

/// Every fixture but DropSecond takes one connection and closes its listener,
/// so a request can only follow the previous one on the connection it left.
/// A loaded machine can outlast the pool's wait for a connection that is
/// still ending, and the server refuses the new one it would open instead;
/// a fresh attempt finds the kept connection idle by then and reuses it.
fn opened(
  url: String,
  attempts: Int,
) -> Result(transport.Connection, transport.Error) {
  case transport.open(transport.options(), url, [], string_tree.new(), 10_000) {
    Ok(connection) -> Ok(connection)
    Error(transport.TransportError(reason)) ->
      case attempts > 1 && string.contains(reason, "econnrefused") {
        True -> {
          process.sleep(100)
          opened(url, attempts - 1)
        }
        False -> Error(transport.TransportError(reason))
      }
    Error(error) -> Error(error)
  }
}

fn body(
  connection: transport.Connection,
  read: BitArray,
) -> Result(BitArray, transport.Error) {
  case transport.receive(connection) {
    Ok(transport.Data(bytes, True)) -> Ok(bit_array.append(read, bytes))
    Ok(transport.Data(bytes, False)) ->
      body(connection, bit_array.append(read, bytes))
    Ok(transport.Headers(..)) ->
      Error(transport.TransportError("headers again"))
    Error(error) -> Error(error)
  }
}
