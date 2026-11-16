//// ChatGPT request shaping. The shared codec owns ordinary Responses encoding.

import albedo/harness/sdk/network_context
import albedo_bytes/ids
import albedo_clock
import albedo_http/body as request_body
import albedo_model as types
import albedo_model/cost
import albedo_model/refusal as openai_refusal
import albedo_openai
import albedo_openai/request as shared
import albedo_openai/stream
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/string_tree.{type StringTree}

pub type Client {
  Client(
    connection: albedo_openai.Client,
    account_id: String,
    session_id: String,
  )
}

pub fn client(
  base_url: String,
  token: String,
  account: String,
  session: String,
) -> Client {
  Client(
    albedo_openai.client(types.Responses, base_url, token),
    account,
    session,
  )
}

pub fn validate(client: Client, model: String) -> Result(Nil, types.Error) {
  use _ <- result.try(albedo_openai.validate_client(client.connection))
  case
    albedo_openai.unsafe_header(model)
    || list.any([client.account_id, client.session_id], fn(id) {
      string.trim(id) == "" || albedo_openai.unsafe_header(id)
    })
  {
    True -> Error(types.InvalidRequest("invalid Codex request identity"))
    False -> Ok(Nil)
  }
}

pub fn headers(
  client: Client,
  model: String,
  service_tier: option.Option(String),
) -> List(#(String, String)) {
  let hint = case service_tier {
    Some(tier) -> "model=" <> model <> ";tier=" <> tier
    None -> "model=" <> model
  }
  let headers = [
    #("chatgpt-account-id", client.account_id),
    #("originator", "albedo"),
    #("user-agent", "albedo"),
    #("openai-beta", "responses=experimental"),
    #("x-codex-routing-hint", hint),
    #("session_id", client.session_id),
    #("x-client-request-id", ids.random_hex(16)),
  ]
  albedo_openai.headers(client.connection, headers)
}

pub fn stream(
  client: Client,
  request: types.Request,
  on_event: fn(types.Event) -> types.Control,
) -> Result(types.Turn, types.Error) {
  use _ <- result.try(validate(client, request.model))
  use body <- result.try(encode(
    client.session_id,
    client.connection.protocol,
    request,
  ))
  let connection = client.connection
  albedo_openai.exchange(
    albedo_openai.Exchange(
      string.remove_suffix(connection.base_url, "/") <> "/codex/responses",
      headers(client, request.model, request.options.service_tier),
      // The Codex CLI sends this endpoint zstd bodies by default.
      request_body.zstd(body),
      connection.timeout_ms,
      None,
      connection.max_event_bytes,
      // This endpoint can send SSE under a generic content type.
      False,
      refusal: refusal,
    ),
    network_context.transport(),
    stream.reducer_with(connection.protocol, cost.none),
    on_event,
  )
}

/// Codex's failures read as OpenAI's, except a 429, whose body says whether a
/// usage limit (lasting, until its reset) or a rate limit (brief) was hit.
pub fn refusal(status: Int, body: String) -> types.Error {
  case openai_refusal.openai(status, body), status {
    types.Refused(_, at, detail), 429 ->
      case usage_limit(body, albedo_clock.system_ms()) {
        Ok(#(until, lasting)) ->
          types.Refused(
            types.RateLimited(types.RateLimit(
              Some(case lasting {
                True -> types.Lasting
                False -> types.Brief
              }),
              Some(until),
              None,
            )),
            at,
            detail,
          )
        Error(Nil) ->
          types.Refused(
            types.RateLimited(types.RateLimit(None, None, None)),
            at,
            detail,
          )
      }
    refused, _ -> refused
  }
}

fn usage_limit(body: String, now: Int) -> Result(#(Int, Bool), Nil) {
  let field = fn(path) {
    json.parse(body, decode.at(path, decode.string)) |> result.unwrap("")
  }
  let seconds = fn(path) {
    json.parse(body, decode.at(path, decode.int)) |> result.unwrap(0)
  }
  case field(["error", "type"]) {
    "usage_limit_reached" | "usage_not_included" -> {
      let at = seconds(["error", "resets_at"]) * 1000
      let remaining = seconds(["error", "resets_in_seconds"])
      Ok(#(
        case at > now, remaining > 0 {
          True, _ -> at
          False, True -> now + remaining * 1000
          _, _ -> now + 900_000
        },
        True,
      ))
    }
    "rate_limit_exceeded" -> {
      // Baseline reads this field at the response root for rate limits.
      let remaining = seconds(["resets_in_seconds"])
      Ok(#(
        now
          + case remaining > 0 {
          True -> remaining * 1000
          False -> 30_000
        },
        False,
      ))
    }
    // The edge's burst answer names its limit only in a `detail` sentence.
    _ ->
      case
        field(["error", "code"]) == "rate_limit_exceeded"
        || string.contains(string.lowercase(field(["detail"])), "rate limit")
      {
        True -> Ok(#(now + 30_000, False))
        False -> Error(Nil)
      }
  }
}

pub fn encode(
  session: String,
  protocol: types.Protocol,
  request: types.Request,
) -> Result(StringTree, types.Error) {
  use fields <- result.try(case protocol {
    types.ChatCompletions -> shared.fields(protocol, request)
    types.Responses -> responses_fields(session, request)
  })
  let fields = case request.tools {
    [] -> fields
    tools ->
      list.key_set(
        fields,
        "tools",
        json.array(tools, fn(tool) {
          let fields = [
            #("name", json.string(tool.name)),
            #("description", json.string(tool.description)),
            #("parameters", tool.parameters),
            #("strict", json.null()),
          ]
          json.object(case protocol {
            types.Responses -> [#("type", json.string("function")), ..fields]
            types.ChatCompletions -> [
              #("type", json.string("function")),
              #("function", json.object(fields)),
            ]
          })
        }),
      )
  }
  Ok(json.to_string_tree(json.object(fields)))
}

fn responses_fields(
  session: String,
  request: types.Request,
) -> Result(List(#(String, json.Json)), types.Error) {
  // Encode the real history once, after inserting the developer context. It
  // follows shared instructions so the common prompt keeps its cache prefix.
  let #(instructions, developer) = case types.split_instructions(request) {
    Some(#(shared, context)) -> #(
      Some(shared),
      Some(string.trim_start(context)),
    )
    None -> #(request.instructions, None)
  }
  use _ <- result.try(shared.validate(request))
  use fields <- result.try(shared.fields(
    types.Responses,
    types.Request(..request, input: [], tools: [], instructions:),
  ))
  use inputs <- result.try(shared.inputs(types.Responses, request.input))
  let inputs = case developer {
    None -> inputs
    Some(context) -> [
      json.object([
        #("role", json.string("developer")),
        #("content", json.string(context)),
      ]),
      ..inputs
    ]
  }
  let fields =
    fields
    |> list.filter(fn(field) {
      !list.contains(
        [
          "max_output_tokens",
          "temperature",
          "top_p",
          "tool_choice",
          "parallel_tool_calls",
          "text",
          "reasoning",
        ],
        field.0,
      )
    })
    |> list.key_set("input", json.preprocessed_array(inputs))
  let options = request.options
  let text = case options.format {
    None -> [#("verbosity", json.string("low"))]
    Some(format) -> [
      #("format", shared.response_format(types.Responses, format)),
      #("verbosity", json.string("low")),
    ]
  }
  let fields = [
    #(
      "tool_choice",
      shared.tool_choice(
        types.Responses,
        option.unwrap(options.tool_choice, types.AutoTool),
      ),
    ),
    #(
      "parallel_tool_calls",
      json.bool(option.unwrap(options.parallel_tool_calls, True)),
    ),
    #("text", json.object(text)),
    #(
      "reasoning",
      json.object(case options.effort {
        Some(effort) -> [
          #("effort", json.string(types.effort_name(effort))),
          #("summary", json.string("auto")),
        ]
        None -> [#("summary", json.string("auto"))]
      }),
    ),
    #("prompt_cache_key", json.string(session)),
    ..fields
  ]
  Ok(case options.cyber_access {
    Some("daybreak_blue") -> [
      #(
        "access_programs",
        json.object([#("cyber", json.string("daybreak_blue"))]),
      ),
      ..fields
    ]
    _ -> fields
  })
}
