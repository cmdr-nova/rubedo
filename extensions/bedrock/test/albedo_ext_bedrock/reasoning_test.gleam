//// Converse reasoning controls, checked against the per-family tables from
//// the Bedrock model documentation (robot-docs/models.md "Profile effort and
//// replay rules"). The defects: a model, inference profile or ARN given
//// another family's fields, a level it does not take, or a scope it is not
//// served in; a model-looking id or a malformed ARN guessed at; sampling or
//// a forced tool a family refuses sent anyway, or one it takes refused or
//// rewritten; and a request without an effort changed at all. AWS's endpoint
//// policy keeps a fake-provider e2e from seeing the signed body.

import albedo_ext_bedrock/converse_stream
import albedo_ext_bedrock/converse_wire
import albedo_ext_bedrock/reasoning
import albedo_ext_bedrock/wire
import albedo_model as types
import albedo_openai
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleam/string_tree

const endpoint = "https://bedrock-runtime.us-east-1.amazonaws.com"

type Family {
  Adaptive
  Opus45
  Nova
  OpenAI
}

const all_scopes = ["us", "eu", "au", "jp", "in", "global", "us-gov"]

const efforts = [
  types.NoReasoning,
  types.Minimal,
  types.Low,
  types.Medium,
  types.High,
  types.XHigh,
  types.Max,
]

const standard = [types.Low, types.Medium, types.High]

const maximum = [types.Low, types.Medium, types.High, types.Max]

const extended = [types.Low, types.Medium, types.High, types.XHigh, types.Max]

/// Each model with verified reasoning controls: its family, the levels it
/// takes and the geographic inference-profile scopes it is served in.
fn table() -> List(#(String, Family, List(types.Effort), List(String))) {
  [
    #("anthropic.claude-opus-4-5-20251101-v1:0", Opus45, standard, [
      "eu",
      "global",
      "us",
    ]),
    #("anthropic.claude-opus-4-6-v1", Adaptive, maximum, [
      "au", "eu", "global", "us",
    ]),
    #("anthropic.claude-sonnet-4-6", Adaptive, maximum, [
      "au", "eu", "global", "jp", "us",
    ]),
    #("anthropic.claude-opus-4-7", Adaptive, extended, [
      "au", "eu", "global", "jp", "us",
    ]),
    #("anthropic.claude-opus-4-8", Adaptive, extended, [
      "au", "eu", "global", "jp", "us-gov", "us",
    ]),
    #("anthropic.claude-opus-5", Adaptive, extended, [
      "au", "eu", "global", "in", "us",
    ]),
    #("anthropic.claude-sonnet-5", Adaptive, extended, [
      "au", "eu", "global", "in", "us",
    ]),
    #("anthropic.claude-opus-5-5", Adaptive, extended, [
      "au", "eu", "global", "jp", "us",
    ]),
    #("anthropic.claude-sonnet-5-5", Adaptive, extended, [
      "au", "eu", "global", "us",
    ]),
    #("anthropic.claude-haiku-5-5", Adaptive, extended, [
      "au", "eu", "global", "jp", "us",
    ]),
    #("anthropic.claude-fable-5", Adaptive, standard, ["global", "us"]),
    #("anthropic.claude-fable-5-1", Adaptive, extended, ["global", "us"]),
    #("anthropic.claude-mythos-5-1", Adaptive, extended, ["global", "us"]),
    #("amazon.nova-2-lite-v1:0", Nova, standard, ["eu", "global", "jp", "us"]),
    #("openai.gpt-oss-120b-1:0", OpenAI, standard, ["us-gov"]),
    #("openai.gpt-oss-20b-1:0", OpenAI, standard, ["us-gov"]),
  ]
}

/// Every way to name a model, with the scope it asks for ("" for none). The
/// ARN regions follow AWS's grammar, [a-z0-9-]{1,20}, which is syntax and
/// not a lookup of where the model runs.
fn identities(base: String) -> List(#(String, String)) {
  list.flatten([
    [#(base, "")],
    list.map(all_scopes, fn(scope) { #(scope <> "." <> base, scope) }),
    list.map(["us-east-1", "a", "0", "-", string.repeat("a", 20)], fn(region) {
      #("arn:aws:bedrock:" <> region <> "::foundation-model/" <> base, "")
    }),
    [
      #("arn:aws-us-gov:bedrock:us-gov-west-1::foundation-model/" <> base, ""),
    ],
    list.map(all_scopes, fn(scope) {
      #(
        "arn:aws:bedrock:us-west-2:123456789012:inference-profile/"
          <> scope
          <> "."
          <> base,
        scope,
      )
    }),
  ])
}

/// Every level asked for goes out as the nearest the model takes, in its
/// family's fields, on both operations and on the model's own path; a scope
/// the model is not served in has no mapping.
pub fn every_model_identity_sends_its_family_effort_fields_test() -> Nil {
  use #(base, family, levels, scopes) <- list.each(table())
  use #(model, scope) <- list.each(identities(base))
  let levels = case scope == "" || list.contains(scopes, scope) {
    True -> levels
    False -> []
  }
  assert reasoning.efforts(model) == levels as model
  use asked <- list.each(efforts)
  let expected = case nearest(asked, levels) {
    Some(level) -> Some(fields(family, name(level)))
    None -> None
  }
  use streaming <- list.each([True, False])
  let plain = encode(request(model, None), streaming)
  let assert Ok(exchange) =
    converse_wire.encode_for_operation(
      wire.Bearer("fixture"),
      endpoint,
      0,
      request(model, Some(asked)),
      streaming,
    )
  let body = parse(string_tree.to_string(exchange.body))
  assert optional(body, ["additionalModelRequestFields"], decode.dynamic)
    == option.map(expected, value)
    as model
  assert exchange.url == plain.url as model
}

/// The level a model takes nearest the one asked for: the highest it takes
/// at or below, else the lowest above (robot-docs/models.md).
fn nearest(
  asked: types.Effort,
  levels: List(types.Effort),
) -> Option(types.Effort) {
  let rank = fn(level) {
    let assert Ok(#(_, rank)) =
      list.index_map(efforts, fn(effort, index) { #(effort, index) })
      |> list.find(fn(pair) { pair.0 == level })
    rank
  }
  let below =
    list.filter(levels, fn(level) { rank(level) <= rank(asked) })
    |> list.reverse
  let above = list.filter(levels, fn(level) { rank(level) > rank(asked) })
  case below, above {
    [level, ..], _ -> Some(level)
    [], [level, ..] -> Some(level)
    [], [] -> None
  }
}

fn name(level: types.Effort) -> String {
  case level {
    types.Low -> "low"
    types.Medium -> "medium"
    types.High -> "high"
    types.XHigh -> "xhigh"
    types.Max -> "max"
    _ -> panic as "no verified model takes this level"
  }
}

fn fields(family: Family, effort: String) -> Json {
  let output = #(
    "output_config",
    json.object([#("effort", json.string(effort))]),
  )
  case family {
    Adaptive ->
      json.object([
        #("thinking", json.object([#("type", json.string("adaptive"))])),
        output,
      ])
    Opus45 ->
      json.object([
        #("anthropic_beta", json.array(["effort-2025-11-24"], json.string)),
        output,
      ])
    Nova ->
      json.object([
        #(
          "reasoningConfig",
          json.object([
            #("type", json.string("enabled")),
            #("maxReasoningEffort", json.string(effort)),
          ]),
        ),
      ])
    OpenAI -> json.object([#("reasoning_effort", json.string(effort))])
  }
}

/// Without a verified mapping a model takes no reasoning fields, and a
/// request without an effort leaves every model's body byte for byte as
/// it was, sampling included and unvalidated.
pub fn requests_without_a_verified_mapping_are_sent_unchanged_test() -> Nil {
  let unmapped = [
    "unknown-model",
    "prefix-anthropic.claude-opus-4-6-v1",
    "anthropic.claude-opus-4-6-v1:99",
    "anthropic.claude-opus-9",
    "anthropic.claude-sonnet-4-5-20250929-v1:0",
    "anthropic.claude-3-7-sonnet-20250219-v1:0",
    "anthropic.claude-mythos-5",
    "amazon.nova-pro-v1:0",
    "amazon.nova-2-pro-v1:0",
    "deepseek.r1-v1:0",
    "deepseek.v3-v1:0",
    "us.openai.gpt-6.1-sol",
    "openai.gpt-oss-120b",
    "vendor/anthropic.claude-opus-4-6-v1",
    "arn:aws:bedrock:us-east-1:123456789012:application-inference-profile/anthropic.claude-opus-4-6-v1",
    "arn:aws:bedrock:us-east-1:123456789012:custom-model/anthropic.claude-opus-4-6-v1",
    "arn:aws:bedrock:us-east-1:123456789012:inference-profile/opaque",
    "arn:aws:bedrock:us-east-1:123456789012:foundation-model/anthropic.claude-opus-4-6-v1",
    "arn:aws:bedrock:us-east-1::foundation-model/us.anthropic.claude-opus-4-6-v1",
    "arn:aws:bedrock:us-east-1:invalid:inference-profile/us.anthropic.claude-opus-4-6-v1",
    "arn:aws:bedrock:us-east-1:12345:inference-profile/us.anthropic.claude-opus-4-6-v1",
    "arn:aws:bedrock:us-east-1:1234567890123:inference-profile/us.anthropic.claude-opus-4-6-v1",
    "arn:aws:bedrock:us-east-1:123456789012:inference-profile/us.anthropic.claude-opus-4-6-v1/extra",
    "arn:aws:sagemaker:us-east-1:123456789012:inference-profile/us.anthropic.claude-opus-4-6-v1",
    ..list.flat_map(
      [
        "",
        "!",
        "US-EAST-1",
        "us_east_1",
        "us.east.1",
        "é",
        string.repeat("a", 21),
      ],
      fn(region) {
        [
          "arn:aws:bedrock:"
            <> region
            <> "::foundation-model/anthropic.claude-opus-4-6-v1",
          "arn:aws:bedrock:"
            <> region
            <> ":123456789012:inference-profile/us.anthropic.claude-opus-4-6-v1",
        ]
      },
    )
  ]
  list.each(unmapped, fn(model) {
    assert reasoning.efforts(model) == [] as model
    use asked <- list.each(efforts)
    assert reasoning.additional_fields(request(model, Some(asked))) == Ok(None)
      as model
  })
  use model <- list.each(list.append(
    unmapped,
    list.map(table(), fn(row) { row.0 }),
  ))
  use streaming <- list.each([True, False])
  assert string_tree.to_string(encode(request(model, None), streaming).body)
    == "{\"system\":[{\"text\":\"be precise\"}],\"messages\":[{\"role\":\"user\",\"content\":[{\"text\":\"hello\"}]}],\"inferenceConfig\":{\"maxTokens\":100}}"
    as model
  let sampled =
    types.Request(
      ..request(model, None),
      options: types.Options(
        ..types.defaults,
        temperature: Some(0.7),
        top_p: Some(0.9),
      ),
    )
  assert string_tree.to_string(encode(sampled, streaming).body)
    == "{\"system\":[{\"text\":\"be precise\"}],\"messages\":[{\"role\":\"user\",\"content\":[{\"text\":\"hello\"}]}],\"inferenceConfig\":{\"topP\":0.9,\"temperature\":0.7,\"maxTokens\":100}}"
    as model
}

type Controls {
  Controls(
    effort: types.Effort,
    temperature: Option(Float),
    top_p: Option(Float),
    forced: Option(types.ToolChoice),
  )
}

/// Each family's documented sampling and tool-choice rules while it reasons.
/// A combination it takes goes out exactly as asked; one it refuses fails
/// before sending, under every name for the model and on both operations.
pub fn each_family_takes_only_its_documented_sampling_and_tool_choice_test() -> Nil {
  let low = fn(temperature, top_p) {
    Controls(types.Low, temperature, top_p, None)
  }
  let forced = fn(choice) { Controls(types.Low, None, None, Some(choice)) }
  let any = types.AnyTool
  let named = types.NamedTool("lookup")
  let adaptive_refusals = [
    #(low(Some(1.0), None), False),
    #(low(None, Some(0.9)), False),
    #(forced(any), False),
    #(forced(named), False),
    #(low(None, None), True),
  ]
  // Fable and Mythos reason with temperature 1.0 or unset. Fable 5 takes a
  // top_p in [0.99, 1.0) beside it; 5.1 takes exactly 0.99, never both.
  let fable = [
    #(low(Some(1.0), None), True),
    #(low(None, Some(0.99)), True),
    #(low(Some(0.7), None), False),
    #(low(Some(0.99), None), False),
    #(low(None, Some(0.989)), False),
    #(low(None, Some(1.0)), False),
    #(forced(any), False),
    #(forced(named), False),
  ]
  let table = [
    #("anthropic.claude-opus-4-6-v1", adaptive_refusals),
    #("anthropic.claude-opus-4-7", adaptive_refusals),
    #(
      "anthropic.claude-fable-5",
      list.append(fable, [
        #(low(None, Some(0.995)), True),
        #(low(Some(1.0), Some(0.995)), True),
      ]),
    ),
    #(
      "anthropic.claude-fable-5-1",
      list.append(fable, [
        #(low(None, Some(0.995)), False),
        #(low(Some(1.0), Some(0.99)), False),
      ]),
    ),
    #(
      "anthropic.claude-mythos-5-1",
      list.append(fable, [
        #(low(None, Some(0.995)), False),
        #(low(Some(1.0), Some(0.99)), False),
      ]),
    ),
    // Nova's high effort excludes sampling; its lower levels take it.
    #("amazon.nova-2-lite-v1:0", [
      #(Controls(types.High, Some(0.7), None, None), False),
      #(Controls(types.High, None, Some(0.9), None), False),
      #(Controls(types.Low, Some(0.7), Some(0.9), None), True),
      #(Controls(types.Medium, Some(0.7), Some(0.9), None), True),
    ]),
    // Opus 4.5's effort is not thinking: sampling and forced tools stay.
    #("anthropic.claude-opus-4-5-20251101-v1:0", [
      #(low(Some(0.7), Some(0.9)), True),
      #(forced(any), True),
    ]),
    #("openai.gpt-oss-120b-1:0", [#(low(Some(0.7), Some(0.9)), True)]),
  ]
  use #(base, rows) <- list.each(table)
  use #(model, scope) <- list.each(identities(base))
  use <- guard(scope != "" && reasoning.efforts(model) == [])
  use #(controls, accepted) <- list.each(rows)
  let request =
    types.Request(
      ..request(model, Some(controls.effort)),
      tools: [
        types.Tool(
          "lookup",
          "Find item",
          json.object([#("type", json.string("object"))]),
          False,
        ),
      ],
      options: types.Options(
        ..types.defaults,
        effort: Some(controls.effort),
        temperature: controls.temperature,
        top_p: controls.top_p,
        tool_choice: controls.forced,
      ),
    )
  use streaming <- list.each([True, False])
  let result =
    converse_wire.encode_for_operation(
      wire.Bearer("fixture"),
      endpoint,
      0,
      request,
      streaming,
    )
  case accepted, result {
    True, Ok(exchange) -> {
      let body = parse(string_tree.to_string(exchange.body))
      assert optional(body, ["inferenceConfig", "temperature"], decode.float)
        == controls.temperature
        as model
      assert optional(body, ["inferenceConfig", "topP"], decode.float)
        == controls.top_p
        as model
    }
    False, Error(types.InvalidRequest(_)) -> Nil
    _, _ ->
      panic as {
        model
        <> " "
        <> string.inspect(controls)
        <> ": "
        <> string.inspect(result)
      }
  }
}

/// Changing the effort changes only the reasoning fields: native replay,
/// its cross-model guard, tool schemas and cache controls stay as they were.
pub fn effort_leaves_replay_tools_and_cache_controls_unchanged_test() -> Nil {
  let model = "anthropic.claude-opus-4-6-v1"
  let assert Ok(turn) =
    converse_stream.decode_response_for_model(
      model,
      "{\"output\":{\"message\":{\"role\":\"assistant\",\"content\":[{\"reasoningContent\":{\"reasoningText\":{\"text\":\"hmm\",\"signature\":\"signed\",\"future\":{\"v\":3}},\"vendor\":\"opaque\"}},{\"toolUse\":{\"toolUseId\":\"c\",\"name\":\"lookup\",\"input\":{\"q\":1},\"future\":\"keep\"}}]}},\"stopReason\":\"tool_use\",\"usage\":{\"inputTokens\":1,\"outputTokens\":2}}",
    )
  let schema =
    json.object([
      #("type", json.string("object")),
      #(
        "properties",
        json.object([
          #(
            "count",
            json.object([
              #("type", json.string("integer")),
              #("minimum", json.int(1)),
              #("maximum", json.int(10)),
            ]),
          ),
        ]),
      ),
      #("required", json.array(["count"], json.string)),
      #("additionalProperties", json.bool(False)),
    ])
  let with = fn(model, effort) {
    types.Request(
      ..request(model, effort),
      input: [types.User("go"), ..list.map(turn.output, types.Replay)],
      tools: [types.Tool("lookup", "Find item", schema, True)],
    )
  }
  let strip = fn(body: Dynamic) {
    let assert Ok(fields) =
      decode.run(body, decode.dict(decode.string, decode.dynamic))
    fields
  }
  use streaming <- list.each([True, False])
  let plain =
    parse(string_tree.to_string(encode(with(model, None), streaming).body))
  use level <- list.each([types.Low, types.High, types.Max])
  let body =
    parse(string_tree.to_string(
      encode(with(model, Some(level)), streaming).body,
    ))
  let fields = strip(body)
  assert dict.delete(fields, "additionalModelRequestFields") == strip(plain)
  let assert Error(types.InvalidRequest(_)) =
    converse_wire.encode_body(with("anthropic.claude-sonnet-4-6", Some(level)))
  Nil
}

// ---- helpers ---------------------------------------------------------------------

fn request(model: String, effort: Option(types.Effort)) -> types.Request {
  types.Request(
    model,
    Some("be precise"),
    [types.User("hello")],
    [],
    Some(100),
    types.Options(..types.defaults, effort: effort),
  )
}

fn encode(request: types.Request, streaming: Bool) -> albedo_openai.Exchange {
  let assert Ok(exchange) =
    converse_wire.encode_for_operation(
      wire.Bearer("fixture"),
      endpoint,
      0,
      request,
      streaming,
    )
  exchange
}

fn parse(text: String) -> Dynamic {
  let assert Ok(value) = json.parse(text, decode.dynamic)
  value
}

fn value(json: Json) -> Dynamic {
  parse(json.to_string(json))
}

fn optional(
  value: Dynamic,
  path: List(String),
  decoder: decode.Decoder(a),
) -> Option(a) {
  decode.run(value, decode.at(path, decoder)) |> option.from_result
}

fn guard(skip: Bool, then: fn() -> Nil) -> Nil {
  case skip {
    True -> Nil
    False -> then()
  }
}
