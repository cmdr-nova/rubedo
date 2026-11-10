//// Streaming OpenAI Responses and Chat Completions for the Erlang target.
////
//// ```gleam
//// let client = openai.client(types.Responses, "https://api.openai.com/v1", key)
//// let request = openai.request(model, [types.User("hello")])
//// let result = openai.stream(client, request, fn(event) {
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

import albedo/openai_api/cost
import albedo/openai_api/request
import albedo/openai_api/sse
import albedo/openai_api/stream as reducer
import albedo/openai_api/stream_http
import albedo/openai_api/types.{
  type Client, type Control, type Error, type Event, type Input, type Protocol,
  type Request, type Turn, ChatCompletions, Responses,
}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree.{type StringTree}

/// base_url is the API root, e.g. https://api.openai.com/v1, not a full route.
/// An empty api_key omits Authorization for local compatible servers.
pub fn client(protocol: Protocol, base_url: String, api_key: String) -> Client {
  types.Client(
    protocol,
    base_url,
    api_key,
    timeout_ms: 60_000,
    max_event_bytes: 8 * 1024 * 1024,
    policy: types.OpenAI,
  )
}

/// ChatGPT subscription transport. OAuth and account selection stay outside
/// the protocol adapter; this client owns only Codex wire policy.
pub fn codex_client(
  base_url: String,
  access_token: String,
  account_id: String,
  session_id: String,
) -> Client {
  types.Client(
    ..client(Responses, base_url, access_token),
    policy: types.Codex(account_id, session_id),
  )
}

/// OpenCode Go subscription transport: Chat Completions with per-conversation
/// `x-opencode-session` routing and prompt-cache affinity.
pub fn opencode_go_client(
  base_url: String,
  api_key: String,
  session_id: String,
  org_id: String,
) -> Client {
  types.Client(
    ..client(ChatCompletions, base_url, api_key),
    policy: types.OpenCodeGo(session_id, org_id),
  )
}

/// Mistral's own Chat Completions, keyed to `session_id` for cache affinity.
pub fn mistral_client(
  base_url: String,
  api_key: String,
  session_id: String,
) -> Client {
  types.Client(
    ..client(ChatCompletions, base_url, api_key),
    policy: types.Mistral(session_id),
  )
}

/// GitHub Copilot's client: GitHub's own client identity on every request, and
/// the session as the interaction id Copilot's request accounting sees.
pub fn copilot_client(
  base_url: String,
  api_key: String,
  session_id: String,
) -> Client {
  types.Client(
    ..client(ChatCompletions, base_url, api_key),
    timeout_ms: 120_000,
    policy: types.GitHubCopilot(session_id),
  )
}

/// OpenCode Zen transport carrying OpenCode's own client identity: the user
/// agent its binary launches with, the session and project headers its model
/// requests send, and `session_id` — which the gateway only accepts in the
/// shape OpenCode mints, `ses_` then nine hex then `ffe` then fourteen base62.
pub fn opencode_zen_client(
  base_url: String,
  api_key: String,
  session_id: String,
  project_id: String,
  user_agent: String,
) -> Client {
  types.Client(
    ..client(ChatCompletions, base_url, api_key),
    policy: types.OpenCodeZen(session_id, project_id, user_agent),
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
  on_event: fn(Event) -> Control,
  cost: cost.Reader,
) -> Result(Turn, Error) {
  stream_with(
    client,
    request,
    reducer.reducer_with(client.protocol, cost),
    on_event,
  )
}

/// Standard request encoding with a custom stream reducer. Providers with
/// their own request fields use `stream_encoded` instead.
pub fn stream_with(
  client: Client,
  request: Request,
  reducer: reducer.Reducer,
  on_event: fn(Event) -> Control,
) -> Result(Turn, Error) {
  stream_encoded(client, request, request.encode, reducer, on_event)
}

/// The adapter supplies its request encoder; transport and stream reduction stay shared.
pub fn stream_encoded(
  client: Client,
  request: Request,
  encode: fn(Protocol, Request) -> Result(StringTree, Error),
  reducer: reducer.Reducer,
  on_event: fn(Event) -> Control,
) -> Result(Turn, Error) {
  use _ <- result.try(validate_client(client))
  use _ <- result.try(validate_policy(client.policy, request.model))
  use body <- result.try(encode(client.protocol, request))
  let path = case client.policy, client.protocol {
    types.Codex(_, _), _ -> "/codex/responses"
    _, Responses -> "/responses"
    _, ChatCompletions -> "/chat/completions"
  }
  exchange(
    Exchange(
      string.remove_suffix(client.base_url, "/") <> path,
      request_headers(client, request),
      body,
      client.timeout_ms,
      None,
      client.max_event_bytes,
      // ChatGPT's Codex endpoint currently streams valid SSE with a generic
      // content type. Its framing, not that header, is authoritative.
      require_event_stream: case client.policy {
        types.Codex(_, _) -> False
        types.OpenAI
        | types.OpenCodeGo(_, _)
        | types.OpenCodeZen(_, _, _)
        | types.Mistral(_)
        | types.GitHubCopilot(_) -> True
      },
    ),
    reducer,
    on_event,
  )
}

/// The headers a streaming request for `model` carries through `client`.
pub fn headers(client: Client, model: String) -> List(#(String, String)) {
  headers_for(client, model, None)
}

pub fn request_headers(
  client: Client,
  request: Request,
) -> List(#(String, String)) {
  let headers = headers_for(client, request.model, request.options.service_tier)
  case client.policy {
    // Copilot bills and rate-limits a request differently depending on who
    // started it, so the header follows the conversation, not the client.
    types.GitHubCopilot(session_id) -> {
      let vision = case request_has_images(request) {
        True -> [#("copilot-vision-request", "true")]
        False -> []
      }
      [
        #("x-initiator", copilot_initiator(request)),
        #("x-interaction-id", session_id),
        #("x-interaction-type", "conversation-agent"),
        #("openai-intent", "conversation-edits"),
        ..list.append(vision, headers)
      ]
    }
    _ -> headers
  }
}

/// Copilot's API version, which its model endpoint asks for as well.
pub const copilot_api_version = "2026-08-01"

/// The client identity Copilot's API accepts. GitHub checks
/// `copilot-integration-id` against a fixed list of integrations and answers
/// `bad request: unknown Copilot-Integration-Id` for any other value, so an
/// extension sending `albedo` gets a 400, and there is no way to register one.
/// This is the identity the chat clients present, borrowed along with the OAuth
/// app the sign-in uses, and named as borrowed in robot-docs/auth.md.
pub const copilot_identity =
  CopilotIdentity(
    integration_id: "vscode-chat",
    editor_version: "vscode/1.104.1",
    editor_plugin_version: "copilot-chat/0.30.0",
    user_agent: "GitHubCopilotChat/0.30.0",
  )

pub type CopilotIdentity {
  CopilotIdentity(
    integration_id: String,
    editor_version: String,
    editor_plugin_version: String,
    user_agent: String,
  )
}

/// Who started the request: user text with nothing after it is the person's own
/// message, everything else is the agent continuing a turn.
fn copilot_initiator(request: Request) -> String {
  case list.last(request.input) {
    Ok(types.User(_)) | Ok(types.UserImage(_, _)) -> "user"
    _ -> "agent"
  }
}

fn request_has_images(request: Request) -> Bool {
  list.any(request.input, fn(input) {
    case input {
      types.UserImage(_, images) -> !list.is_empty(images)
      types.ToolOutput(images:, ..) -> !list.is_empty(images)
      _ -> False
    }
  })
}

fn headers_for(
  client: Client,
  model: String,
  service_tier: Option(String),
) -> List(#(String, String)) {
  let routing_hint = case service_tier {
    Some(tier) -> "model=" <> model <> ";tier=" <> tier
    None -> "model=" <> model
  }
  let headers = [
    #("content-type", "application/json"),
    #("accept", "text/event-stream"),
  ]
  let headers = case client.policy {
    types.OpenAI | types.Mistral(_) -> headers
    types.GitHubCopilot(_) -> [
      #("user-agent", copilot_identity.user_agent),
      #("editor-version", copilot_identity.editor_version),
      #("editor-plugin-version", copilot_identity.editor_plugin_version),
      #("copilot-integration-id", copilot_identity.integration_id),
      #("x-github-api-version", copilot_api_version),
      ..headers
    ]
    types.OpenCodeZen(session_id, project_id, user_agent) -> [
      #("user-agent", user_agent),
      #("x-opencode-client", "cli"),
      #("x-opencode-session", session_id),
      #("x-opencode-session-id", session_id),
      #("x-session-affinity", session_id),
      #("x-session-id", session_id),
      #("x-opencode-project", project_id),
      ..headers
    ]
    types.OpenCodeGo(session_id, org_id) -> {
      let headers = [
        #("user-agent", "albedo/1.0"),
        #("x-opencode-client", "albedo"),
        #("x-opencode-session", session_id),
        ..headers
      ]
      case org_id {
        "" -> headers
        _ -> [#("x-opencode-org-id", org_id), ..headers]
      }
    }
    types.Codex(account_id, session_id) -> [
      #("chatgpt-account-id", account_id),
      #("originator", "albedo"),
      #("user-agent", "albedo"),
      #("openai-beta", "responses=experimental"),
      #("x-codex-routing-hint", routing_hint),
      #("session_id", session_id),
      #("x-client-request-id", new_request_id()),
      ..headers
    ]
  }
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
  )
}

fn validate_client(client: Client) -> Result(Nil, Error) {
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

fn validate_policy(
  policy: types.ProviderPolicy,
  model: String,
) -> Result(Nil, Error) {
  case policy {
    types.OpenAI -> Ok(Nil)
    types.Mistral(session_id) ->
      case string.trim(session_id) == "" || unsafe_header(session_id) {
        True -> Error(types.InvalidRequest("invalid Mistral session identity"))
        False -> Ok(Nil)
      }
    types.OpenCodeZen(session_id, project_id, user_agent) ->
      case
        string.trim(session_id) == ""
        || string.trim(user_agent) == ""
        || unsafe_header(session_id)
        || unsafe_header(project_id)
        || unsafe_header(user_agent)
      {
        True ->
          Error(types.InvalidRequest("invalid OpenCode Zen session identity"))
        False -> Ok(Nil)
      }
    types.OpenCodeGo(session_id, org_id) ->
      case
        string.trim(session_id) == ""
        || unsafe_header(session_id)
        || unsafe_header(org_id)
      {
        True ->
          Error(types.InvalidRequest("invalid OpenCode Go session identity"))
        False -> Ok(Nil)
      }
    types.GitHubCopilot(session_id) ->
      case
        string.trim(session_id) == ""
        || unsafe_header(session_id)
        || unsafe_header(model)
      {
        True ->
          Error(types.InvalidRequest("invalid GitHub Copilot session identity"))
        False -> Ok(Nil)
      }
    types.Codex(account_id, session_id) ->
      case
        unsafe_header(model)
        || list.any([account_id, session_id], fn(id) {
          string.trim(id) == "" || unsafe_header(id)
        })
      {
        True -> Error(types.InvalidRequest("invalid Codex request identity"))
        False -> Ok(Nil)
      }
  }
}

fn unsafe_header(value: String) -> Bool {
  string.contains(value, "\r") || string.contains(value, "\n")
}

/// Stream one turn, settling it only once the response is complete.
pub fn exchange(
  exchange: Exchange,
  reducer: reducer.Reducer,
  on_event: fn(Event) -> Control,
) -> Result(Turn, Error) {
  stream_http.exchange(to_pump(exchange), wire(exchange), reducer, on_event)
}

/// The pump's view of `exchange`: where the request goes and its budgets.
pub fn to_pump(exchange: Exchange) -> stream_http.Exchange {
  stream_http.Exchange(
    exchange.url,
    exchange.headers,
    exchange.body,
    exchange.timeout_ms,
    exchange.first_event_timeout_ms,
    exchange.max_event_bytes,
  )
}

/// SSE framing: the body carries `data` payloads, and a response without the
/// event-stream content type is only an error body when nothing requires one.
fn wire(exchange: Exchange) -> stream_http.Wire(sse.Parser, sse.Event) {
  stream_http.Wire(
    start: sse.new,
    feed: fn(parser, chunk) {
      sse.feed(parser, chunk) |> result.map_error(sse_error)
    },
    finish: fn(parser) { sse.finish(parser) |> result.map_error(sse_error) },
    payload: fn(event: sse.Event) { Ok(event.data) },
    body: fn(headers) {
      case event_stream(headers) || !exchange.require_event_stream {
        True -> stream_http.Pump
        False -> stream_http.HttpError
      }
    },
    settle: stream_http.BeforeEnd,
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

@external(erlang, "albedo_native", "new_id")
fn new_request_id() -> String
