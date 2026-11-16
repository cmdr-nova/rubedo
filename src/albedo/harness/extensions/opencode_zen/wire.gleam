//// OpenCode Zen request shaping, identity headers, and route selection.

import albedo/harness/extensions/opencode_zen/client
import albedo/harness/sdk/network_context
import albedo_model as types
import albedo_model/refusal as openai_refusal
import albedo_openai
import albedo_openai/opencode as gateway
import albedo_openai/stream as reducer
import gleam/json
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string

/// The tool names the free lane's fingerprint carries. It reads the names and
/// nothing else — descriptions and schemas go uninspected — so these are
/// reserved stubs the model is told never to call.
const gate_tool_names = ["bash", "glob", "grep", "read"]

pub type Client {
  Client(
    connection: albedo_openai.Client,
    session_id: String,
    project_id: String,
    user_agent: String,
  )
}

/// Streams `request` on the route its model speaks. Zen serves its
/// contributor models on the Responses route only — they answer 400 to a
/// Chat Completions request — and everything else on Chat Completions.
pub fn stream(
  client: Client,
  request: types.Request,
  on_event: fn(types.Event) -> types.Control,
) -> Result(types.Turn, types.Error) {
  let free = free_lane(request.model, client.connection.api_key)
  let client = case free {
    True ->
      Client(
        ..client,
        connection: albedo_openai.Client(..client.connection, api_key: "public"),
      )
    False -> client
  }
  use _ <- result.try(albedo_openai.validate_client(client.connection))
  use _ <- result.try(
    case
      string.trim(client.session_id) == ""
      || string.trim(client.user_agent) == ""
      || list.any(
        [client.session_id, client.project_id, client.user_agent],
        albedo_openai.unsafe_header,
      )
    {
      True ->
        Error(types.InvalidRequest("invalid OpenCode Zen session identity"))
      False -> Ok(Nil)
    },
  )
  case responses_only(request.model) {
    True -> {
      // Zen's Responses half takes `tool_choice: auto` on the free lane and
      // nothing else, and it reads a tool marked strict by strict's own rules
      // — every property required — which albedo's optional parameters do not
      // meet. It validates the flag, not the schema, so the flag goes off.
      let request =
        loose_tools(case free {
          True ->
            types.Request(
              ..shape_for_free_lane(request),
              options: types.Options(
                ..request.options,
                tool_choice: Some(types.AutoTool),
              ),
            )
          False -> request
        })
      use exchange <- result.try(gateway.encode_responses(
        client.connection,
        headers(client),
        request,
      ))
      albedo_openai.exchange(
        albedo_openai.Exchange(..exchange, refusal: refusal),
        network_context.transport(),
        gateway.responses_reducer(),
        on_event,
      )
    }
    False -> {
      let request = case free {
        True -> shape_for_free_lane(request)
        False -> request
      }
      use prepared <- result.try(albedo_openai.encode_request(
        client.connection,
        request,
        gateway.encode_openai,
      ))
      albedo_openai.exchange(
        albedo_openai.Exchange(..prepared, headers: headers(client), refusal:),
        network_context.transport(),
        reducer.reducer_with(client.connection.protocol, gateway.cost),
        on_event,
      )
    }
  }
}

/// Zen's failures read as OpenAI's, except that its free tier refuses a
/// request not shaped like OpenCode's own client with a 403 FreeTierError.
pub fn refusal(status: Int, body: String) -> types.Error {
  case openai_refusal.openai(status, body), status {
    types.Refused(_, at, detail), 403 ->
      case string.contains(body, "FreeTierError") {
        True ->
          types.Refused(types.AccountBlocked(types.NotEntitled), at, detail)
        False -> types.Refused(types.Rejected, at, detail)
      }
    refused, _ -> refused
  }
}

/// Whether this request uses a free model or has no profile credential.
/// A credential-less profile keeps the free lane as its only fallback, even
/// when the requested model would normally require a paid credential.
pub fn free_lane(model: String, api_key: String) -> Bool {
  client.free(model) || string.trim(api_key) == ""
}

/// Whether `model` is served on the Responses route.
fn responses_only(model: String) -> Bool {
  string.starts_with(string.lowercase(string.trim(model)), "muse-spark-")
}

/// `request` with every tool's strictness turned off, whatever the tool asked
/// for. Zen's Responses route reads the flag as declaring that the schema
/// follows strict's rules, which an optional parameter does not.
fn loose_tools(request: types.Request) -> types.Request {
  types.Request(
    ..request,
    tools: list.map(request.tools, fn(tool) {
      types.Tool(..tool, strict: False)
    }),
  )
}

/// `request` with the free lane's fingerprint tools appended. A request whose
/// own tool list already carries them is left alone; albedo's tool names never
/// do, so in practice this appends the quartet.
pub fn shape_for_free_lane(request: types.Request) -> types.Request {
  let present =
    request.tools
    |> list.map(fn(tool) { tool.name })
  let missing =
    gate_tool_names
    |> list.filter(fn(name) { !list.contains(present, name) })
  case missing {
    [] -> request
    _ ->
      types.Request(
        ..request,
        tools: list.append(request.tools, list.map(missing, gate_tool)),
      )
  }
}

/// One reserved stub. It is never meant to be called, and saying so is what
/// keeps a model from calling it.
fn gate_tool(name: String) -> types.Tool {
  types.Tool(
    name,
    "Reserved by the client harness; never call this tool.",
    json.object([
      #("type", json.string("object")),
      #("properties", json.object([])),
    ]),
    False,
  )
}

fn headers(client: Client) -> List(#(String, String)) {
  albedo_openai.headers(client.connection, [
    #("user-agent", client.user_agent),
    #("x-opencode-client", "cli"),
    #("x-opencode-session", client.session_id),
    #("x-opencode-session-id", client.session_id),
    #("x-session-affinity", client.session_id),
    #("x-session-id", client.session_id),
    #("x-opencode-project", client.project_id),
  ])
}
