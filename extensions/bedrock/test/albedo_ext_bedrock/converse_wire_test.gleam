// Fixed AWS endpoint restrictions prevent the shared provider E2E fake from
// testing encoded ARN paths, runtime-only policy, and opaque durable replay.
// These tests use no credentials or network and inspect native JSON bodies.

import albedo_ext_bedrock/converse_stream
import albedo_ext_bedrock/converse_wire as wire
import albedo_ext_bedrock/fast
import albedo_ext_bedrock/wire as messages
import albedo_model as types
import albedo_openai
import aws_sigv4
import gleam/bit_array
import gleam/crypto
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/string_tree

const endpoint = "https://bedrock-runtime.us-east-1.amazonaws.com"

fn request() -> types.Request {
  types.Request(
    "meta.llama3-3-70b-instruct-v1:0",
    Some("be precise"),
    [types.User("hello")],
    [],
    Some(100),
    types.defaults,
  )
}

fn body(request: types.Request) -> Dynamic {
  let assert Ok(tree) = wire.encode_body(request)
  let assert Ok(value) = json.parse(string_tree.to_string(tree), decode.dynamic)
  value
}

fn at(value: Dynamic, path: List(String), decoder: decode.Decoder(a)) -> a {
  let assert Ok(value) = decode.run(value, decode.at(path, decoder))
  value
}

fn tool() -> types.Tool {
  types.Tool(
    "lookup",
    "Find item",
    json.object([
      #("type", json.string("object")),
      #(
        "properties",
        json.object([#("id", json.object([#("type", json.string("string"))]))]),
      ),
      #("required", json.array(["id"], json.string)),
    ]),
    False,
  )
}

pub fn non_claude_body_has_native_messages_inference_and_system_test() -> Nil {
  let value =
    body(
      types.Request(
        ..request(),
        options: types.Options(
          ..types.defaults,
          temperature: Some(0.2),
          top_p: Some(0.9),
          stop: ["END"],
        ),
      ),
    )
  assert at(value, ["inferenceConfig", "maxTokens"], decode.int) == 100
  assert at(value, ["inferenceConfig", "temperature"], decode.float) == 0.2
  assert at(value, ["inferenceConfig", "topP"], decode.float) == 0.9
  assert at(
      value,
      ["inferenceConfig", "stopSequences"],
      decode.list(decode.string),
    )
    == ["END"]
  let assert [system] = at(value, ["system"], decode.list(decode.dynamic))
  assert at(system, ["text"], decode.string) == "be precise"
  let assert [message] = at(value, ["messages"], decode.list(decode.dynamic))
  assert at(message, ["role"], decode.string) == "user"
  let assert [block] = at(message, ["content"], decode.list(decode.dynamic))
  assert at(block, ["text"], decode.string) == "hello"
  Nil
}

pub fn endpoint_and_auth_are_converse_specific_test() -> Nil {
  let assert Ok(exchange) =
    wire.encode(
      messages.Bearer("fixture-token"),
      endpoint,
      1_700_000_000,
      request(),
    )
  assert exchange.url
    == endpoint <> "/model/meta.llama3-3-70b-instruct-v1%3A0/converse-stream"
  assert list.contains(exchange.headers, #(
    "authorization",
    "Bearer fixture-token",
  ))
  assert !list.contains(exchange.headers, #("x-api-key", "fixture-token"))
  assert list.contains(exchange.headers, #(
    "accept",
    "application/vnd.amazon.eventstream",
  ))
  assert !exchange.require_event_stream
  let assert Error(types.InvalidRequest(_)) =
    wire.encode(
      messages.Bearer("fixture"),
      "https://bedrock-mantle.us-east-1.amazonaws.com",
      0,
      request(),
    )
  let assert Error(types.InvalidRequest(_)) =
    wire.encode(messages.Bearer("bad\nkey"), endpoint, 0, request())
  let assert Error(types.InvalidRequest(_)) =
    wire.target("https://bedrock-runtime.us-east-1.amazonaws.com/path")
  Nil
}

pub fn model_arns_are_one_encoded_segment_and_synchronous_path_differs_test() -> Nil {
  let arn =
    "arn:aws:bedrock:us-east-1:123456789012:inference-profile/us.meta.llama:0"
  let path = wire.model_path(arn)
  assert string.contains(path, "inference-profile%2Fus.meta.llama%3A0")
  assert wire.model_path("a b%+") == "/model/a%20b%25%2B/converse-stream"
  let assert Ok(albedo_openai.Exchange(url: url, headers: headers, ..)) =
    wire.encode_for_operation(
      messages.Bearer("fixture"),
      endpoint,
      0,
      types.Request(..request(), model: arn),
      False,
    )
  assert string.ends_with(url, "/converse")
  assert list.contains(headers, #("accept", "application/json"))
  Nil
}

pub fn tool_schema_is_unchanged_and_unknown_forced_family_rejected_test() -> Nil {
  let value = body(types.Request(..request(), tools: [tool()]))
  let assert [spec] =
    at(value, ["toolConfig", "tools"], decode.list(decode.dynamic))
  let assert Ok(original_schema) =
    json.parse(
      json.to_string(tool().parameters),
      decode.dict(decode.string, decode.dynamic),
    )
  assert at(
      spec,
      ["toolSpec", "inputSchema", "json"],
      decode.dict(decode.string, decode.dynamic),
    )
    == original_schema
  let assert Error(types.Unsupported(_)) =
    wire.encode_body(
      types.Request(
        ..request(),
        tools: [tool()],
        options: types.Options(
          ..types.defaults,
          tool_choice: Some(types.AnyTool),
        ),
      ),
    )
  let nova =
    body(
      types.Request(
        ..request(),
        model: "amazon.nova-pro-v1:0",
        tools: [tool()],
        options: types.Options(
          ..types.defaults,
          tool_choice: Some(types.NamedTool("lookup")),
        ),
      ),
    )
  assert at(nova, ["toolConfig", "toolChoice", "tool", "name"], decode.string)
    == "lookup"
  let disabled =
    body(
      types.Request(
        ..request(),
        tools: [tool()],
        options: types.Options(
          ..types.defaults,
          tool_choice: Some(types.NoTool),
        ),
      ),
    )
  let assert Error(_) =
    decode.run(
      disabled,
      decode.field("toolConfig", decode.dynamic, decode.success),
    )
  Nil
}

pub fn unsupported_controls_and_invalid_numbers_fail_instead_of_disappearing_test() -> Nil {
  // An effort is the provider's to map; a model without a verified mapping
  // takes none.
  let plain = body(request())
  assert body(
      types.Request(
        ..request(),
        options: types.Options(..types.defaults, effort: Some(types.High)),
      ),
    )
    == plain
  let assert Error(types.Unsupported(_)) =
    wire.encode_body(
      types.Request(
        ..request(),
        options: types.Options(..types.defaults, format: Some(types.JsonObject)),
      ),
    )
  let assert Error(types.Unsupported(_)) =
    wire.encode_body(
      types.Request(
        ..request(),
        options: types.Options(
          ..types.defaults,
          parallel_tool_calls: Some(False),
        ),
      ),
    )
  let assert Error(types.InvalidRequest(_)) =
    wire.encode_body(types.Request(..request(), max_output_tokens: Some(-1)))
  let assert Error(types.InvalidRequest(_)) =
    wire.encode_body(
      types.Request(
        ..request(),
        options: types.Options(..types.defaults, temperature: Some(1.1)),
      ),
    )
  Nil
}

pub fn chat_replay_and_two_tool_outputs_keep_every_model_id_test() -> Nil {
  let assert Ok(item) =
    json.parse(
      "{\"role\":\"assistant\",\"content\":\"looking\",\"tool_calls\":[{\"id\":\"provider/id:1\",\"type\":\"function\",\"function\":{\"name\":\"lookup\",\"arguments\":\"{\\\"id\\\":\\\"a\\\"}\"}},{\"id\":\"provider/id:2\",\"type\":\"function\",\"function\":{\"name\":\"lookup\",\"arguments\":\"{\\\"id\\\":\\\"b\\\"}\"}}]}",
      types.replay_decoder(types.ChatCompletions),
    )
  let value =
    body(
      types.Request(..request(), input: [
        types.User("start"),
        types.Replay(item),
        types.ToolOutput("provider/id:1", "A", []),
        types.ToolOutput("provider/id:2", "B", []),
      ]),
    )
  let assert [_, assistant, results] =
    at(value, ["messages"], decode.list(decode.dynamic))
  let assert [text, call_one, call_two] =
    at(assistant, ["content"], decode.list(decode.dynamic))
  assert at(text, ["text"], decode.string) == "looking"
  assert at(call_one, ["toolUse", "toolUseId"], decode.string)
    == "provider/id:1"
  assert at(call_two, ["toolUse", "toolUseId"], decode.string)
    == "provider/id:2"
  let assert [result_one, result_two] =
    at(results, ["content"], decode.list(decode.dynamic))
  assert at(result_one, ["toolResult", "toolUseId"], decode.string)
    == "provider/id:1"
  assert at(result_two, ["toolResult", "toolUseId"], decode.string)
    == "provider/id:2"
  Nil
}

pub fn synchronous_reasoning_replay_keeps_exact_opaque_fields_test() -> Nil {
  let assert Ok(turn) =
    converse_stream.decode_response_for_model(
      "meta.llama3-3-70b-instruct-v1:0",
      "{\"output\":{\"message\":{\"role\":\"assistant\",\"content\":[{\"reasoningContent\":{\"reasoningText\":{\"text\":\"hmm\",\"signature\":\"signed\",\"future\":{\"v\":3}},\"vendor\":\"opaque\"}},{\"text\":\"answer\"}]}},\"stopReason\":\"end_turn\",\"usage\":{\"inputTokens\":1,\"outputTokens\":2}}",
    )
  let assert [item] = turn.output
  let value =
    body(
      types.Request(..request(), input: [types.User("hi"), types.Replay(item)]),
    )
  let assert [_, assistant] =
    at(value, ["messages"], decode.list(decode.dynamic))
  let assert [thought, text] =
    at(assistant, ["content"], decode.list(decode.dynamic))
  assert at(
      thought,
      ["reasoningContent", "reasoningText", "signature"],
      decode.string,
    )
    == "signed"
  assert at(
      thought,
      ["reasoningContent", "reasoningText", "future", "v"],
      decode.int,
    )
    == 3
  assert at(thought, ["reasoningContent", "vendor"], decode.string) == "opaque"
  assert at(text, ["text"], decode.string) == "answer"
  Nil
}

pub fn replay_refuses_responses_and_broken_tool_json_test() -> Nil {
  let assert Ok(item) =
    json.parse(
      "{\"type\":\"message\",\"role\":\"assistant\"}",
      types.replay_decoder(types.Responses),
    )
  let assert Error(types.InvalidRequest(_)) =
    wire.encode_body(types.Request(..request(), input: [types.Replay(item)]))
  let assert Ok(item) =
    json.parse(
      "{\"role\":\"assistant\",\"tool_calls\":[{\"id\":\"c\",\"function\":{\"name\":\"lookup\",\"arguments\":\"broken\"}}]}",
      types.replay_decoder(types.ChatCompletions),
    )
  let assert Error(types.InvalidRequest(_)) =
    wire.encode_body(types.Request(..request(), input: [types.Replay(item)]))
  Nil
}

pub fn signed_reasoning_refuses_cross_model_replay_and_plain_text_remains_portable_test() -> Nil {
  let assert Ok(turn) =
    converse_stream.decode_response_for_model(
      "deepseek.r1-v1:0",
      "{\"output\":{\"message\":{\"role\":\"assistant\",\"content\":[{\"reasoningContent\":{\"reasoningText\":{\"text\":\"hmm\",\"signature\":\"signed\"}}},{\"text\":\"answer\"}]}},\"stopReason\":\"end_turn\",\"usage\":{\"inputTokens\":1,\"outputTokens\":2}}",
    )
  let input = list.map(turn.output, types.Replay)
  let assert Error(types.InvalidRequest(_)) =
    wire.encode_body(
      types.Request(..request(), model: "amazon.nova-pro-v1:0", input: [
        types.User("go"),
        ..input
      ]),
    )
  let assert Ok(_) =
    wire.encode_body(
      types.Request(..request(), model: "deepseek.r1-v1:0", input: [
        types.User("go"),
        ..input
      ]),
    )
  let plain = {
    let state = converse_stream.reducer_for_model("amazon.nova-pro-v1:0")
    let state =
      list.fold(
        [
          "{\"messageStart\":{\"role\":\"assistant\"}}",
          "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"text\":\"portable\"}}}",
          "{\"contentBlockStop\":{\"contentBlockIndex\":0}}",
          "{\"messageStop\":{\"stopReason\":\"end_turn\"}}",
          "{\"metadata\":{\"usage\":{\"inputTokens\":10,\"outputTokens\":5,\"totalTokens\":15,\"cacheReadInputTokens\":2,\"cacheWriteInputTokens\":3}}}",
        ],
        state,
        fn(s, data) {
          let assert Ok(#(s, _, None)) = s.feed(data)
          s
        },
      )
    let assert Ok(turn) = state.finish()
    turn
  }
  let assert Ok(_) =
    wire.encode_body(
      types.Request(..request(), input: [
        types.User("go"),
        ..list.map(plain.output, types.Replay)
      ]),
    )
  Nil
}

pub fn missing_model_origin_cannot_replay_signed_reasoning_test() -> Nil {
  let assert Ok(turn) =
    converse_stream.decode_response(
      "{\"output\":{\"message\":{\"role\":\"assistant\",\"content\":[{\"reasoningContent\":{\"reasoningText\":{\"text\":\"hmm\",\"signature\":\"signed\"}}},{\"text\":\"answer\"}]}},\"stopReason\":\"end_turn\",\"usage\":{\"inputTokens\":1,\"outputTokens\":2}}",
    )
  let assert Error(types.InvalidRequest(_)) =
    wire.encode_body(
      types.Request(..request(), input: list.map(turn.output, types.Replay)),
    )
  Nil
}

// Count wire headers, not just the presence of a pair. Duplicate content-type
// changes AWS's canonical value to application/json,application/json.
fn header(headers: List(#(String, String)), name: String) -> String {
  let assert [#(_, value)] =
    list.filter(headers, fn(pair) { string.lowercase(pair.0) == name })
  value
}

fn hash(value: String) -> String {
  value
  |> bit_array.from_string
  |> crypto.hash(crypto.Sha256, _)
  |> bit_array.base16_encode
  |> string.lowercase
}

pub fn bearer_has_one_content_type_and_accept_for_both_operations_test() -> Nil {
  list.each([True, False], fn(streaming) {
    let assert Ok(exchange) =
      wire.encode_for_operation(
        messages.Bearer("fixture-token"),
        endpoint,
        1_700_000_000,
        request(),
        streaming,
      )
    assert list.length(exchange.headers) == 3
    assert header(exchange.headers, "content-type") == "application/json"
    assert header(exchange.headers, "authorization") == "Bearer fixture-token"
    assert header(exchange.headers, "accept")
      == case streaming {
        True -> "application/vnd.amazon.eventstream"
        False -> "application/json"
      }
  })
}

pub fn top_p_includes_zero_and_one_and_refuses_out_of_range_test() -> Nil {
  list.each([0.0, 1.0], fn(value) {
    let encoded =
      body(
        types.Request(
          ..request(),
          options: types.Options(..types.defaults, top_p: Some(value)),
        ),
      )
    assert at(encoded, ["inferenceConfig", "topP"], decode.float) == value
  })
  list.each([-0.1, 1.1], fn(value) {
    let assert Error(types.InvalidRequest(_)) =
      wire.encode_body(
        types.Request(
          ..request(),
          options: types.Options(..types.defaults, top_p: Some(value)),
        ),
      )
    Nil
  })
}

pub fn strict_is_a_legacy_hint_not_converse_enforcement_and_schema_is_unchanged_test() -> Nil {
  let tool =
    types.Tool(
      ..tool(),
      strict: True,
      parameters: json.object([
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
      ]),
    )
  let strict = body(types.Request(..request(), tools: [tool]))
  let hint_disabled =
    body(types.Request(..request(), tools: [types.Tool(..tool, strict: False)]))
  assert strict == hint_disabled
  let assert [spec] =
    at(strict, ["toolConfig", "tools"], decode.list(decode.dynamic))
  let assert Ok(original) =
    json.parse(json.to_string(tool.parameters), decode.dynamic)
  assert at(spec, ["toolSpec", "inputSchema", "json"], decode.dynamic)
    == original
  let assert Error(_) =
    decode.run(spec, decode.at(["toolSpec", "strict"], decode.dynamic))
  Nil
}

pub fn model_ids_reject_dot_segments_spaces_controls_and_length_without_normalizing_test() -> Nil {
  list.each(
    [
      "",
      ".",
      "..",
      " ",
      " a",
      "a ",
      "a b",
      "a\tb",
      "a\rb",
      "a\nb",
      "a\u{0}b",
      "a\u{7f}b",
      "a\u{85}b",
      string.repeat("a", 2049),
      string.repeat("🦊", 513),
    ],
    fn(model) {
      let assert Error(types.InvalidRequest(_)) =
        wire.encode(
          messages.Bearer("fixture"),
          endpoint,
          0,
          types.Request(..request(), model: model),
        )
      Nil
    },
  )
  list.each(
    [
      "a",
      string.repeat("a", 2048),
      string.repeat("🦊", 512),
      "arn:aws:bedrock:us-east-1:123456789012:inference-profile/us.meta.llama:0",
      "a/b",
      "%2E",
      "%2E%2E",
      "test+model%name🦊",
    ],
    fn(model) {
      let assert Ok(exchange) =
        wire.encode(
          messages.Bearer("fixture"),
          endpoint,
          0,
          types.Request(..request(), model: model),
        )
      assert exchange.url == endpoint <> wire.model_path(model)
    },
  )
}

pub fn native_tool_metadata_replays_exactly_but_cannot_be_dropped_cross_model_test() -> Nil {
  let assert Ok(turn) =
    converse_stream.decode_response_for_model(
      request().model,
      "{\"output\":{\"message\":{\"role\":\"assistant\",\"content\":[{\"toolUse\":{\"toolUseId\":\"provider/id:1\",\"name\":\"lookup\",\"input\":{\"id\":\"a\"},\"future\":{\"binding\":\"keep\"}}}]}},\"stopReason\":\"tool_use\",\"usage\":{\"inputTokens\":1,\"outputTokens\":2}}",
    )
  let assert [types.ToolCall("provider/id:1", "lookup", _)] = turn.tool_calls
  let input = [types.User("go"), ..list.map(turn.output, types.Replay)]
  let exact = body(types.Request(..request(), input: input))
  let assert [_, assistant] =
    at(exact, ["messages"], decode.list(decode.dynamic))
  let assert [block] = at(assistant, ["content"], decode.list(decode.dynamic))
  let assert Ok(original) =
    json.parse(
      "{\"toolUse\":{\"toolUseId\":\"provider/id:1\",\"name\":\"lookup\",\"input\":{\"id\":\"a\"},\"future\":{\"binding\":\"keep\"}}}",
      decode.dynamic,
    )
  assert block == original
  let assert Error(types.InvalidRequest(_)) =
    wire.encode_body(
      types.Request(..request(), model: "amazon.nova-pro-v1:0", input: input),
    )
  Nil
}

fn native_tool_item(tool_use: String) -> types.ReplayItem {
  let assert Ok(item) =
    json.parse(
      "{\"role\":\"assistant\",\"tool_calls\":[{\"id\":\"c\",\"function\":{\"name\":\"lookup\",\"arguments\":\"{}\"}}],\"reasoning_details\":[{\"type\":\"bedrock_converse\",\"model\":\"origin\",\"blocks\":[{\"toolUse\":"
        <> tool_use
        <> "}]}]}",
      types.replay_decoder(types.ChatCompletions),
    )
  item
}

pub fn portable_native_tools_require_exact_validated_id_name_and_object_input_test() -> Nil {
  let assert Ok(turn) =
    converse_stream.decode_response_for_model(
      "amazon.nova-pro-v1:0",
      "{\"output\":{\"message\":{\"role\":\"assistant\",\"content\":[{\"toolUse\":{\"toolUseId\":\"provider/id:1\",\"name\":\"lookup\",\"input\":{\"id\":\"a\"}}}]}},\"stopReason\":\"tool_use\",\"usage\":{\"inputTokens\":1,\"outputTokens\":2}}",
    )
  let encoded =
    body(types.Request(..request(), input: list.map(turn.output, types.Replay)))
  let assert [assistant] =
    at(encoded, ["messages"], decode.list(decode.dynamic))
  let assert [block] = at(assistant, ["content"], decode.list(decode.dynamic))
  assert at(block, ["toolUse", "toolUseId"], decode.string) == "provider/id:1"
  assert at(block, ["toolUse", "name"], decode.string) == "lookup"
  assert at(block, ["toolUse", "input", "id"], decode.string) == "a"
  list.each(
    [
      "{\"toolUseId\":\"c\",\"name\":\"lookup\",\"input\":{},\"future\":null}",
      "{\"toolUseId\":\"\",\"name\":\"lookup\",\"input\":{}}",
      "{\"toolUseId\":1,\"name\":\"lookup\",\"input\":{}}",
      "{\"toolUseId\":\"c\",\"name\":\"\",\"input\":{}}",
      "{\"toolUseId\":\"c\",\"name\":null,\"input\":{}}",
      "{\"toolUseId\":\"c\",\"name\":\"lookup\",\"input\":[]}",
      "{\"toolUseId\":\"c\",\"name\":\"lookup\",\"input\":null}",
      "{\"toolUseId\":\"c\",\"name\":\"lookup\"}",
    ],
    fn(tool_use) {
      let assert Error(types.InvalidRequest(_)) =
        wire.encode_body(
          types.Request(..request(), input: [
            types.Replay(native_tool_item(tool_use)),
          ]),
        )
      Nil
    },
  )
}

pub fn unsigned_native_reasoning_also_requires_exact_nonempty_model_origin_test() -> Nil {
  let response =
    "{\"output\":{\"message\":{\"role\":\"assistant\",\"content\":[{\"reasoningContent\":{\"reasoningText\":{\"text\":\"hmm\"}}},{\"text\":\"answer\"}]}},\"stopReason\":\"end_turn\",\"usage\":{\"inputTokens\":1,\"outputTokens\":2}}"
  let assert Ok(turn) =
    converse_stream.decode_response_for_model(request().model, response)
  let input = list.map(turn.output, types.Replay)
  let exact = body(types.Request(..request(), input: input))
  let assert [assistant] = at(exact, ["messages"], decode.list(decode.dynamic))
  let assert [reasoning, _] =
    at(assistant, ["content"], decode.list(decode.dynamic))
  assert at(
      reasoning,
      ["reasoningContent", "reasoningText", "text"],
      decode.string,
    )
    == "hmm"
  let assert Error(_) =
    decode.run(
      reasoning,
      decode.at(
        ["reasoningContent", "reasoningText", "signature"],
        decode.dynamic,
      ),
    )
  let assert Error(types.InvalidRequest(_)) =
    wire.encode_body(
      types.Request(..request(), model: "amazon.nova-pro-v1:0", input: input),
    )
  let assert Ok(no_origin) = converse_stream.decode_response(response)
  let assert Error(types.InvalidRequest(_)) =
    wire.encode_body(
      types.Request(
        ..request(),
        input: list.map(no_origin.output, types.Replay),
      ),
    )
  Nil
}

// Offline botocore SigV4Auth reference, fixed UTC 20231114T221320Z and
// synthetic credentials. Check the full Authorization and canonical request
// from the actual exchange path/body/headers, not the signer's headers alone.
pub fn actual_wire_has_one_of_each_signed_header_and_matches_aws_sdk_test() -> Nil {
  let fixtures = [
    #(
      "arn:aws:bedrock:us-east-1:123456789012:inference-profile/us.meta.llama:0",
      True,
      Some("session-token"),
      "POST\n/model/arn%253Aaws%253Abedrock%253Aus-east-1%253A123456789012%253Ainference-profile%252Fus.meta.llama%253A0/converse-stream\n\ncontent-type:application/json\nhost:bedrock-runtime.us-east-1.amazonaws.com\nx-amz-content-sha256:526c695c9024a556c6746ca4f91cdd851ed6adb56be6d3c4aa8c1799811d0bcb\nx-amz-date:20231114T221320Z\nx-amz-security-token:session-token\n\ncontent-type;host;x-amz-content-sha256;x-amz-date;x-amz-security-token\n526c695c9024a556c6746ca4f91cdd851ed6adb56be6d3c4aa8c1799811d0bcb",
      "AWS4-HMAC-SHA256 Credential=AKIATEST/20231114/us-east-1/bedrock/aws4_request, SignedHeaders=content-type;host;x-amz-content-sha256;x-amz-date;x-amz-security-token, Signature=ec773ee5ac18afc6b4502e496418213575fb24134296f0404ac0a396f71c90ba",
    ),
    #(
      "meta.llama3-3-70b-instruct-v1:0",
      False,
      None,
      "POST\n/model/meta.llama3-3-70b-instruct-v1%253A0/converse\n\ncontent-type:application/json\nhost:bedrock-runtime.us-east-1.amazonaws.com\nx-amz-content-sha256:526c695c9024a556c6746ca4f91cdd851ed6adb56be6d3c4aa8c1799811d0bcb\nx-amz-date:20231114T221320Z\n\ncontent-type;host;x-amz-content-sha256;x-amz-date\n526c695c9024a556c6746ca4f91cdd851ed6adb56be6d3c4aa8c1799811d0bcb",
      "AWS4-HMAC-SHA256 Credential=AKIATEST/20231114/us-east-1/bedrock/aws4_request, SignedHeaders=content-type;host;x-amz-content-sha256;x-amz-date, Signature=6e94d868aa5f473a256c95d45a646b22f2e002f7564ee8717c484c81d1e2b7c7",
    ),
  ]
  list.each(fixtures, fn(fixture) {
    let #(model, streaming, token, expected_canonical, expected_authorization) =
      fixture
    let assert Ok(exchange) =
      wire.encode_for_operation(
        messages.SigV4(aws_sigv4.Credentials("AKIATEST", "topsecret", token)),
        endpoint,
        1_700_000_000,
        types.Request(..request(), model: model, instructions: None),
        streaming,
      )
    let body = string_tree.to_string(exchange.body)
    assert body
      == "{\"messages\":[{\"role\":\"user\",\"content\":[{\"text\":\"hello\"}]}],\"inferenceConfig\":{\"maxTokens\":100}}"
    let authorization = header(exchange.headers, "authorization")
    assert authorization == expected_authorization
    let assert [_, signing] = string.split(authorization, ", SignedHeaders=")
    let assert [signed_names, _] = string.split(signing, ", Signature=")
    let names = string.split(signed_names, ";")
    assert !list.contains(names, "accept")
    assert list.length(exchange.headers) == list.length(names) + 2
    assert header(exchange.headers, "content-type") == "application/json"
    assert header(exchange.headers, "host")
      == "bedrock-runtime.us-east-1.amazonaws.com"
    assert header(exchange.headers, "x-amz-content-sha256") == hash(body)
    assert header(exchange.headers, "x-amz-date") == "20231114T221320Z"
    assert header(exchange.headers, "accept")
      == case streaming {
        True -> "application/vnd.amazon.eventstream"
        False -> "application/json"
      }
    // Path is already HTTP-escaped. These SDK vectors double-encode only
    // percent because the remaining bytes are unreserved characters or '/'.
    let path = string.replace(exchange.url, endpoint, "")
    let canonical_headers =
      names
      |> list.map(fn(name) {
        name <> ":" <> header(exchange.headers, name) <> "\n"
      })
      |> string.concat
    let canonical =
      "POST\n"
      <> string.replace(path, "%", "%25")
      <> "\n\n"
      <> canonical_headers
      <> "\n"
      <> signed_names
      <> "\n"
      <> hash(body)
    assert canonical == expected_canonical
  })
}

pub fn fast_converse_signs_the_optimized_body_and_default_stays_unset_test() -> Nil {
  let base_url = "https://bedrock-runtime.us-east-2.amazonaws.com"
  let req =
    types.Request(
      ..request(),
      model: "us.anthropic.claude-3-5-haiku-20241022-v1:0",
    )
  let auth =
    messages.SigV4(aws_sigv4.Credentials(
      "fixture-access",
      "fixture-secret",
      None,
    ))
  let assert Ok(normal) = wire.encode(auth, base_url, 1_700_000_000, req)
  let assert Ok(disabled) =
    wire.encode_for_mode(auth, base_url, 1_700_000_000, req, False)
  assert normal == disabled
  let assert Ok(enabled) =
    wire.encode_for_mode(auth, base_url, 1_700_000_000, req, True)
  let encoded = string_tree.to_string(enabled.body)
  let assert Ok(value) = json.parse(encoded, decode.dynamic)
  assert at(value, ["performanceConfig", "latency"], decode.string)
    == "optimized"
  assert !string.contains(
    string_tree.to_string(normal.body),
    "performanceConfig",
  )
  assert !string.contains(encoded, "serviceTier")
  assert !string.contains(encoded, "service_tier")
  // The payload must be changed before SigV4 signs it, not afterwards.
  let digest =
    encoded
    |> bit_array.from_string
    |> crypto.hash(crypto.Sha256, _)
    |> bit_array.base16_encode
    |> string.lowercase
  assert list.contains(enabled.headers, #("x-amz-content-sha256", digest))
  assert enabled.headers != normal.headers
  Nil
}

pub fn fast_converse_requires_the_documented_profile_region_and_endpoint_test() -> Nil {
  let supported = "https://bedrock-runtime.us-east-2.amazonaws.com"
  let model = "us.anthropic.claude-3-5-haiku-20241022-v1:0"
  let req = types.Request(..request(), model: model)
  let auth = messages.Bearer("fixture")
  let assert Ok(_) = wire.encode_for_mode(auth, supported, 0, req, True)
  let assert Error(_) = wire.encode_for_mode(auth, endpoint, 0, req, True)
  let assert Error(_) =
    wire.encode_for_mode(
      auth,
      supported,
      0,
      types.Request(..req, model: "us.anthropic.claude-haiku-4-5-20251001-v1:0"),
      True,
    )
  let assert Error(_) =
    wire.encode_for_mode(
      auth,
      supported,
      0,
      types.Request(..req, model: "anthropic.claude-3-5-haiku-20241022-v1:0"),
      True,
    )
  let assert Error(_) =
    wire.encode_for_mode(
      auth,
      "https://bedrock-mantle.us-east-2.api.aws",
      0,
      req,
      True,
    )
  let assert Error(_) =
    wire.encode_for_mode(
      auth,
      supported,
      0,
      types.Request(
        ..req,
        model: "arn:aws:bedrock:us-east-2:123456789012:application-inference-profile/"
          <> model,
      ),
      True,
    )
  let limited =
    types.Request(
      ..req,
      model: "us.meta.llama3-1-405b-instruct-v1:0",
      max_output_tokens: Some(11_001),
    )
  assert fast.validate(supported, limited, True) != Ok(Nil)
  assert fast.validate(supported, limited, False) == Ok(Nil)
  Nil
}

/// Claude may end a turn with no content at all, often right after a tool
/// result. Replaying that turn sends no assistant message, to the same model
/// or another, instead of refusing every later request in the session.
pub fn an_empty_converse_turn_replays_as_no_message_test() -> Nil {
  let model = request().model
  let reducer = converse_stream.reducer_for_model(model)
  let reducer =
    list.fold(
      [
        "{\"messageStart\":{\"role\":\"assistant\"}}",
        "{\"messageStop\":{\"stopReason\":\"end_turn\"}}",
        "{\"metadata\":{\"usage\":{\"inputTokens\":1,\"outputTokens\":0}}}",
      ],
      reducer,
      fn(reducer, event) {
        let assert Ok(#(next, _, None)) = reducer.feed(event)
        next
      },
    )
  let assert Ok(turn) = reducer.finish()
  let assert [item] = turn.output
  use model <- list.each([model, "mistral.mistral-large-2407-v1:0"])
  let value =
    body(
      types.Request(..request(), model:, input: [
        types.User("hi"),
        types.Replay(item),
        types.User("again"),
      ]),
    )
  let assert [user] = at(value, ["messages"], decode.list(decode.dynamic))
  assert at(user, ["role"], decode.string) == "user"
  assert at(user, ["content"], decode.list(decode.at(["text"], decode.string)))
    == ["hi", "again"]
}
