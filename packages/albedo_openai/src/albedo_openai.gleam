//// Streaming OpenAI Responses and Chat Completions for the Erlang target.
////
//// ```gleam
//// let client = openai.client(types.Responses, "https://api.openai.com/v1", key)
//// let request = openai.request(model, [types.User("hello")])
//// let transport = http.Transport(albedo_http.options(), None)
//// let result = openai.stream(client, request, transport, fn(event) {
////   case event {
////     types.TextDelta(_, _, text) -> io.print(text)
////     _ -> Nil
////   }
////   types.Continue
//// }, cost.gateway)
//// ```
////
//// Callbacks run in the calling process. Returning Stop closes the connection.
//// This module does not retry; the tool loop reissues transient failures.
//// Replay final output using types.Replay; never flatten it to assistant text.
//// Supports text, image input, and function tools. Audio and custom tools are
//// unsupported. Function arguments must be validated before execution.
//// Requires Erlang/OTP 27+ for native JSON. The bounded incremental parser owns
//// SSE framing. HTTP/1.1 is read straight from a socket the caller owns,
//// verified TLS for https, and kept alive between requests to the same host.
//// Requests stay as iodata.

import albedo_model.{
  type Control, type Error, type Event, type Input, type Protocol, type Request,
  type Turn, ChatCompletions, Responses,
} as types
import albedo_model/cost
import albedo_model_stream.{type Reducer}
import albedo_model_stream/http
import albedo_openai/catalog as openai_catalog
import albedo_openai/refusal
import albedo_openai/request
import albedo_openai/stream as reducer
import albedo_sse as sse
import gleam/list
import gleam/option.{type Option, None}
import gleam/result
import gleam/string
import gleam/string_tree.{type StringTree}

/// base_url is the API root, e.g. https://api.openai.com/v1, not a full route.
/// An empty api_key omits Authorization for local compatible servers.
/// Where and how a provider is reached: its protocol, base URL, API key,
/// request timeout, and the largest stream event it may send.
pub type Client {
  Client(
    protocol: Protocol,
    base_url: String,
    api_key: String,
    timeout_ms: Int,
    max_event_bytes: Int,
  )
}

pub fn client(protocol: Protocol, base_url: String, api_key: String) -> Client {
  Client(
    protocol,
    base_url,
    api_key,
    timeout_ms: 300_000,
    max_event_bytes: 8 * 1024 * 1024,
  )
}

pub fn request(model: String, input: List(Input)) -> Request {
  types.Request(model, None, input, [], None, types.defaults)
}

/// Returns final replayable items and tool-call proposals. The caller must validate
/// tool arguments and apply permissions before execution. Non-complete output is
/// explicitly marked; stopping the callback returns Error(Cancelled), not success.
/// Timeout applies to connection startup and the wait for response headers;
/// after them a silent stream is awaited while its connection stays alive.
pub fn stream(
  client: Client,
  request: Request,
  transport: http.Transport,
  on_event: fn(Event) -> Control,
  cost: cost.Reader,
) -> Result(Turn, Error) {
  stream_with(
    client,
    request,
    transport,
    reducer.reducer_with(client.protocol, cost),
    on_event,
  )
}

/// Standard request encoding with a custom stream reducer. Providers with
/// their own request fields use `stream_encoded` instead.
fn stream_with(
  client: Client,
  request: Request,
  transport: http.Transport,
  reducer: Reducer,
  on_event: fn(Event) -> Control,
) -> Result(Turn, Error) {
  stream_encoded(client, request, transport, request.encode, reducer, on_event)
}

/// The adapter supplies its request encoder; transport and stream reduction stay shared.
fn stream_encoded(
  client: Client,
  request: Request,
  transport: http.Transport,
  encode: fn(Protocol, Request) -> Result(StringTree, Error),
  reducer: Reducer,
  on_event: fn(Event) -> Control,
) -> Result(Turn, Error) {
  use prepared <- result.try(encode_request(client, request, encode))
  exchange(prepared, transport, reducer, on_event)
}

/// Prepare a standard OpenAI request; an adapter may replace its URL or headers.
pub fn encode_request(
  client: Client,
  request: Request,
  encode: fn(Protocol, Request) -> Result(StringTree, Error),
) -> Result(Exchange, Error) {
  use _ <- result.try(validate_client(client))
  use body <- result.try(encode(client.protocol, request))
  let path = case client.protocol {
    Responses -> "/responses"
    ChatCompletions -> "/chat/completions"
  }
  Ok(Exchange(
    openai_catalog.root(client.base_url) <> path,
    headers(client, []),
    body,
    client.timeout_ms,
    None,
    client.max_event_bytes,
    require_event_stream: True,
    refusal: refusal.http,
  ))
}

/// Standard JSON/SSE headers and optional bearer authentication.
pub fn headers(
  client: Client,
  extra: List(#(String, String)),
) -> List(#(String, String)) {
  let headers =
    list.append(extra, [
      #("content-type", "application/json"),
      #("accept", "text/event-stream"),
    ])
  case client.api_key {
    "" -> headers
    key -> [#("authorization", "Bearer " <> key), ..headers]
  }
}

/// One streaming POST whose SSE payloads a reducer turns into events and a
/// turn. A provider with its own wire format drives this directly.
///
/// `timeout_ms` bounds connecting and each wait up to the first event; after
/// it a silent body is awaited while TCP keepalive finds the peer alive.
/// With `first_event_timeout_ms`, the headers and the first event share that
/// budget instead, counted from when the request went out: a model that
/// thinks silently before it streams anything gets its own allowance.
pub type Exchange {
  Exchange(
    url: String,
    headers: List(#(String, String)),
    body: StringTree,
    timeout_ms: Int,
    first_event_timeout_ms: Option(Int),
    max_event_bytes: Int,
    require_event_stream: Bool,
    /// How this provider's failure response reads, decoded once here.
    refusal: fn(Int, String) -> Error,
  )
}

pub fn validate_client(client: Client) -> Result(Nil, Error) {
  case
    client.timeout_ms <= 0 || client.max_event_bytes <= 0,
    string.contains(client.api_key, "\r")
    || string.contains(client.api_key, "\n")
    || string.contains(client.base_url, "?")
    || string.contains(client.base_url, "#")
  {
    True, _ ->
      Error(types.InvalidRequest("timeouts and event limits must be positive"))
    _, True -> Error(types.InvalidRequest("invalid API key or base URL"))
    _, _ -> Ok(Nil)
  }
}

pub fn unsafe_header(value: String) -> Bool {
  string.contains(value, "\r") || string.contains(value, "\n")
}

/// Stream one turn, settling it only once the response is complete.
pub fn exchange(
  exchange: Exchange,
  transport: http.Transport,
  reducer: Reducer,
  on_event: fn(Event) -> Control,
) -> Result(Turn, Error) {
  http.exchange(to_pump(exchange), transport, wire(exchange), reducer, on_event)
}

/// Give a provider the chance to recover a selected HTTP refusal before any
/// event reaches the caller. `None` means the exchange was refused in that way.
pub fn exchange_with_recovery(
  exchange: Exchange,
  transport: http.Transport,
  reducer: Reducer,
  on_event: fn(Event) -> Control,
  recover: Option(fn(Int, String) -> Bool),
) -> Result(Option(Turn), Error) {
  http.exchange_with_recovery(
    to_pump(exchange),
    transport,
    wire(exchange),
    reducer,
    on_event,
    recover,
  )
}

/// The pump's view of `exchange`: where the request goes and its budgets.
pub fn to_pump(exchange: Exchange) -> http.Exchange {
  http.Exchange(
    exchange.url,
    exchange.headers,
    exchange.body,
    exchange.timeout_ms,
    exchange.first_event_timeout_ms,
    exchange.max_event_bytes,
    exchange.refusal,
  )
}

/// SSE framing: the body carries `data` payloads, and a response without the
/// event-stream content type is only an error body when nothing requires one.
fn wire(exchange: Exchange) -> http.Wire(sse.Parser, sse.Event) {
  http.Wire(
    start: sse.new,
    feed: fn(parser, chunk) {
      sse.feed(parser, chunk) |> result.map_error(sse_error)
    },
    finish: fn(parser) { sse.finish(parser) |> result.map_error(sse_error) },
    payload: fn(event: sse.Event) { Ok(event.data) },
    body: fn(headers) {
      case event_stream(headers) || !exchange.require_event_stream {
        True -> http.Pump
        False -> http.FailureBody
      }
    },
    settle: http.BeforeEnd,
    discard_on_error: False,
  )
}

fn event_stream(headers: List(#(String, String))) -> Bool {
  list.any(headers, fn(header) {
    let #(name, value) = header
    string.lowercase(name) == "content-type"
    && {
      value
      |> string.split(";")
      |> list.first
      |> result.unwrap("")
      |> string.trim
      |> string.lowercase
    }
    == "text/event-stream"
  })
}

fn sse_error(error: sse.Error) -> Error {
  case error {
    sse.EventTooLarge -> types.EventTooLarge
    sse.InvalidUtf8 -> types.InvalidEvent("invalid UTF-8 in event stream")
    sse.Malformed(message) -> types.InvalidEvent(message)
  }
}
