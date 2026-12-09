//// Converse requests, built and signed without credentials or network. The
//// defects: a body that is not the documented Converse shape (turns lost,
//// merged wrongly or reordered, images, tool results or replayed calls
//// misencoded, settings dropped or invented, tool schemas rewritten); the
//// two operations disagreeing; headers duplicated or a signature over other
//// bytes; a control Converse cannot carry silently dropped; a model id
//// escaped wrongly; and native replay blocks lost, or sent to a model that
//// cannot read them. The AWS endpoint policy keeps a fake-provider e2e from
//// seeing any of this.

import albedo_ext_bedrock/converse_stream
import albedo_ext_bedrock/converse_wire as wire
import albedo_ext_bedrock/fast
import albedo_ext_bedrock/wire as messages
import albedo_model as types
import albedo_openai
import albedo_property
import aws_sigv4
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/string_tree
import qcheck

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

pub fn replay_refuses_responses_items_test() -> Nil {
  let assert Ok(item) =
    json.parse(
      "{\"type\":\"message\",\"role\":\"assistant\"}",
      types.replay_decoder(types.Responses),
    )
  let assert Error(types.InvalidRequest(_)) =
    wire.encode_body(types.Request(..request(), input: [types.Replay(item)]))
  Nil
}

/// fix(bedrock): a call whose arguments were broken or not an object, from a
/// chat provider before a model switch, made every later request refuse.
pub fn replay_sends_unusable_tool_arguments_as_empty_input_test() -> Nil {
  ["broken", "[1]", "null", "{\\\"q\\\":1}"]
  |> list.each(fn(arguments) {
    let assert Ok(item) =
      json.parse(
        "{\"role\":\"assistant\",\"tool_calls\":[{\"id\":\"c\",\"function\":{\"name\":\"lookup\",\"arguments\":\""
          <> arguments
          <> "\"}}]}",
        types.replay_decoder(types.ChatCompletions),
      )
    let value = body(types.Request(..request(), input: [types.Replay(item)]))
    let assert [message, ..] =
      at(value, ["messages"], decode.list(decode.dynamic))
    let assert [block, ..] =
      at(message, ["content"], decode.list(decode.dynamic))
    let input =
      at(block, ["toolUse", "input"], decode.dict(decode.string, decode.int))
    assert dict.to_list(input)
      == case arguments {
        "{" <> _ -> [#("q", 1)]
        _ -> []
      }
  })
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

/// A request Converse cannot carry fails before anything is signed or sent,
/// instead of losing the control it asked for.
pub fn requests_converse_cannot_carry_fail_before_signing_test() -> Nil {
  let options = fn(change: fn(types.Options) -> types.Options) {
    types.Request(..request(), options: change(types.defaults))
  }
  let forced = fn(choice) {
    types.Request(
      ..request(),
      tools: [tool()],
      options: types.Options(..types.defaults, tool_choice: Some(choice)),
    )
  }
  let invalid = "invalid"
  let unsupported = "unsupported"
  use #(auth, base, request, expected) <- list.each([
    #(
      messages.Bearer("fixture"),
      endpoint,
      options(fn(o) { types.Options(..o, format: Some(types.JsonObject)) }),
      unsupported,
    ),
    #(
      messages.Bearer("fixture"),
      endpoint,
      options(fn(o) { types.Options(..o, parallel_tool_calls: Some(False)) }),
      unsupported,
    ),
    // Forcing a tool is documented only for Claude and Nova.
    #(messages.Bearer("fixture"), endpoint, forced(types.AnyTool), unsupported),
    #(
      messages.Bearer("fixture"),
      endpoint,
      forced(types.NamedTool("lookup")),
      unsupported,
    ),
    #(
      messages.Bearer("fixture"),
      endpoint,
      types.Request(
        ..forced(types.NamedTool("missing")),
        model: "amazon.nova-pro-v1:0",
      ),
      invalid,
    ),
    #(
      messages.Bearer("fixture"),
      endpoint,
      options(fn(o) { types.Options(..o, tool_choice: Some(types.AnyTool)) }),
      invalid,
    ),
    #(
      messages.Bearer("fixture"),
      endpoint,
      types.Request(..request(), max_output_tokens: Some(0)),
      invalid,
    ),
    #(
      messages.Bearer("fixture"),
      endpoint,
      types.Request(..request(), max_output_tokens: Some(-1)),
      invalid,
    ),
    #(
      messages.Bearer("fixture"),
      endpoint,
      options(fn(o) { types.Options(..o, temperature: Some(1.1)) }),
      invalid,
    ),
    #(
      messages.Bearer("fixture"),
      endpoint,
      options(fn(o) { types.Options(..o, temperature: Some(-0.1)) }),
      invalid,
    ),
    #(
      messages.Bearer("fixture"),
      endpoint,
      options(fn(o) { types.Options(..o, top_p: Some(1.1)) }),
      invalid,
    ),
    #(
      messages.Bearer("fixture"),
      endpoint,
      options(fn(o) { types.Options(..o, top_p: Some(-0.1)) }),
      invalid,
    ),
    #(
      messages.Bearer("fixture"),
      endpoint,
      types.Request(..request(), tools: [
        types.Tool(
          ..tool(),
          parameters: json.object([#("type", json.string("array"))]),
        ),
      ]),
      invalid,
    ),
    #(
      messages.Bearer("fixture"),
      endpoint,
      types.Request(..request(), input: []),
      invalid,
    ),
    #(messages.Bearer("bad\nkey"), endpoint, request(), invalid),
    #(messages.Bearer(""), endpoint, request(), invalid),
    // Mantle serves no Converse, and an endpoint is a host, not a path.
    #(
      messages.Bearer("fixture"),
      "https://bedrock-mantle.us-east-1.amazonaws.com",
      request(),
      invalid,
    ),
    #(messages.Bearer("fixture"), endpoint <> "/path", request(), invalid),
  ])
  use streaming <- list.each([True, False])
  let result = wire.encode_for_operation(auth, base, 0, request, streaming)
  let kind = case result {
    Error(types.InvalidRequest(_)) -> invalid
    Error(types.Unsupported(_)) -> unsupported
    _ -> string.inspect(result)
  }
  assert kind == expected as string.inspect(request)
}

// ---- generated requests ---------------------------------------------------------

type Call {
  Call(id: String, name: String, input: String)
}

/// One input, as the test builds it and the reference projects it.
type Turn {
  Said(String)
  Answered(String)
  Showed(String, List(#(String, String)))
  Returned(String, String, List(#(String, String)))
  Replayed(String, List(Call))
}

type Generated {
  Generated(
    model: String,
    instructions: option.Option(String),
    turns: List(Turn),
    tools: List(#(String, Bool)),
    temperature: option.Option(Float),
    top_p: option.Option(Float),
    stop: List(String),
    max: option.Option(Int),
    choice: option.Option(types.ToolChoice),
  )
}

/// Any request Converse can carry is sent as the documented Converse shape:
/// system, messages with same-role turns merged, images and tool results as
/// their blocks, replayed calls as toolUse, inference settings present only
/// when set, tools with their schemas unchanged. Both operations send the
/// same body, to their own path, with one of each header, and SigV4 signs
/// the body it sends.
pub fn a_converse_request_body_is_the_documented_projection_test_() -> albedo_property.Timed {
  use <- albedo_property.within(600)
  use generated <- albedo_property.run(300, generated())
  let request = to_request(generated)
  let #(projected, count) = projection(generated)
  let assert Ok(expected) =
    json.parse(json.to_string(projected), decode.dynamic)
  use streaming <- list.each([True, False])
  use <- bool.lazy_guard(count == 0, fn() {
    // Converse needs a message; a history that projects to none is refused.
    let assert Error(types.InvalidRequest(_)) =
      wire.encode_for_operation(
        messages.Bearer("fixture-token"),
        endpoint,
        0,
        request,
        streaming,
      )
    Nil
  })
  let assert Ok(exchange) =
    wire.encode_for_operation(
      messages.Bearer("fixture-token"),
      endpoint,
      0,
      request,
      streaming,
    )
  let sent = string_tree.to_string(exchange.body)
  assert json.parse(sent, decode.dynamic) == Ok(expected)
  assert exchange.url
    == endpoint
    <> case generated.model {
      "amazon.nova-pro-v1:0" -> "/model/amazon.nova-pro-v1%3A0"
      _ -> "/model/meta.llama3-3-70b-instruct-v1%3A0"
    }
    <> case streaming {
      True -> "/converse-stream"
      False -> "/converse"
    }
  let accept = case streaming {
    True -> "application/vnd.amazon.eventstream"
    False -> "application/json"
  }
  assert list.sort(exchange.headers, fn(a, b) { string.compare(a.0, b.0) })
    == [
      #("accept", accept),
      #("authorization", "Bearer fixture-token"),
      #("content-type", "application/json"),
    ]
  let assert Ok(signed) =
    wire.encode_for_operation(
      messages.SigV4(aws_sigv4.Credentials("AKIATEST", "topsecret", None)),
      endpoint,
      1_700_000_000,
      request,
      streaming,
    )
  assert string_tree.to_string(signed.body) == sent
  assert header(signed.headers, "x-amz-content-sha256") == hash(sent)
  assert header(signed.headers, "accept") == accept
}

fn to_request(generated: Generated) -> types.Request {
  let image = fn(pair: #(String, String)) {
    let assert Ok(image) = types.image(pair.0, pair.1, 10, 20, 30)
    image
  }
  types.Request(
    generated.model,
    generated.instructions,
    list.map(generated.turns, fn(turn) {
      case turn {
        Said(text) -> types.User(text)
        Answered(text) -> types.Assistant(text)
        Showed(text, images) -> types.UserImage(text, list.map(images, image))
        Returned(id, output, images) ->
          types.ToolOutput(id, output, list.map(images, image))
        Replayed(text, calls) -> {
          let message =
            json.object([
              #("role", json.string("assistant")),
              #("content", json.string(text)),
              #(
                "tool_calls",
                json.array(calls, fn(call) {
                  json.object([
                    #("id", json.string(call.id)),
                    #("type", json.string("function")),
                    #(
                      "function",
                      json.object([
                        #("name", json.string(call.name)),
                        #("arguments", json.string(call.input)),
                      ]),
                    ),
                  ])
                }),
              ),
            ])
          let assert Ok(item) =
            json.parse(
              json.to_string(message),
              types.replay_decoder(types.ChatCompletions),
            )
          types.Replay(item)
        }
      }
    }),
    list.map(generated.tools, fn(tool) {
      types.Tool(tool.0, "Use " <> tool.0, schema(tool.0), tool.1)
    }),
    generated.max,
    types.Options(
      ..types.defaults,
      temperature: generated.temperature,
      top_p: generated.top_p,
      stop: generated.stop,
      tool_choice: generated.choice,
    ),
  )
}

fn schema(name: String) -> json.Json {
  json.object([
    #("type", json.string("object")),
    #(
      "properties",
      json.object([
        #(
          name,
          json.object([
            #("type", json.string("integer")),
            #("minimum", json.int(1)),
          ]),
        ),
      ]),
    ),
    #("required", json.array([name], json.string)),
    #("additionalProperties", json.bool(False)),
  ])
}

/// The Converse request body, from the Converse API reference: Message,
/// ContentBlock, ToolResultBlock, ImageBlock, InferenceConfiguration and
/// ToolConfiguration. Roles alternate, so neighbouring turns of one role
/// share a message.
fn projection(generated: Generated) -> #(json.Json, Int) {
  let messages =
    list.fold(generated.turns, [], fn(messages, turn) {
      let #(role, blocks) = turn_blocks(turn)
      case blocks, messages {
        [], _ -> messages
        _, [#(last, previous), ..rest] if last == role -> [
          #(role, list.append(previous, blocks)),
          ..rest
        ]
        _, _ -> [#(role, blocks), ..messages]
      }
    })
    |> list.reverse
  let inference =
    list.flatten([
      present("maxTokens", generated.max, json.int),
      present("temperature", generated.temperature, json.float),
      present("topP", generated.top_p, json.float),
      case generated.stop {
        [] -> []
        stops -> [#("stopSequences", json.array(stops, json.string))]
      },
    ])
  let tools = case generated.tools, generated.choice {
    [], _ | _, Some(types.NoTool) -> []
    tools, choice -> [
      #(
        "toolConfig",
        json.object([
          #(
            "tools",
            json.array(tools, fn(tool) {
              json.object([
                #(
                  "toolSpec",
                  json.object([
                    #("name", json.string(tool.0)),
                    #("description", json.string("Use " <> tool.0)),
                    #("inputSchema", json.object([#("json", schema(tool.0))])),
                  ]),
                ),
              ])
            }),
          ),
          ..case choice {
            Some(types.AutoTool) -> [
              #("toolChoice", json.object([#("auto", json.object([]))])),
            ]
            Some(types.AnyTool) -> [
              #("toolChoice", json.object([#("any", json.object([]))])),
            ]
            Some(types.NamedTool(name)) -> [
              #(
                "toolChoice",
                json.object([
                  #("tool", json.object([#("name", json.string(name))])),
                ]),
              ),
            ]
            _ -> []
          }
        ]),
      ),
    ]
  }
  let body =
    json.object(
      list.flatten([
        case generated.instructions {
          Some("") | None -> []
          Some(system) -> [
            #("system", json.preprocessed_array([text_block(system)])),
          ]
        },
        [
          #(
            "messages",
            json.array(messages, fn(message) {
              json.object([
                #("role", json.string(message.0)),
                #("content", json.preprocessed_array(message.1)),
              ])
            }),
          ),
          #("inferenceConfig", json.object(inference)),
        ],
        tools,
      ]),
    )
  #(body, list.length(messages))
}

fn text_block(text: String) -> json.Json {
  json.object([#("text", json.string(text))])
}

fn image_block(pair: #(String, String)) -> json.Json {
  json.object([
    #(
      "image",
      json.object([
        #("format", json.string(string.drop_start(pair.0, 6))),
        #("source", json.object([#("bytes", json.string(pair.1))])),
      ]),
    ),
  ])
}

fn unless_empty(value: String, block: json.Json) -> List(json.Json) {
  case value {
    "" -> []
    _ -> [block]
  }
}

fn turn_blocks(turn: Turn) -> #(String, List(json.Json)) {
  case turn {
    Said(said) -> #("user", [text_block(said)])
    Answered(said) -> #("assistant", [text_block(said)])
    Showed(said, images) -> #(
      "user",
      list.append(
        unless_empty(said, text_block(said)),
        list.map(images, image_block),
      ),
    )
    Returned(id, output, images) -> #("user", [
      json.object([
        #(
          "toolResult",
          json.object([
            #("toolUseId", json.string(id)),
            #(
              "content",
              json.preprocessed_array([
                text_block(output),
                ..list.map(images, image_block)
              ]),
            ),
          ]),
        ),
      ]),
    ])
    Replayed(said, calls) -> #(
      "assistant",
      list.append(
        unless_empty(said, text_block(said)),
        list.map(calls, fn(call) {
          let assert Ok(input) = json.parse(call.input, decode.dynamic)
          json.object([
            #(
              "toolUse",
              json.object([
                #("toolUseId", json.string(call.id)),
                #("name", json.string(call.name)),
                #("input", types.encode_value(input)),
              ]),
            ),
          ])
        }),
      ),
    )
  }
}

fn present(
  name: String,
  value: option.Option(a),
  encode: fn(a) -> json.Json,
) -> List(#(String, json.Json)) {
  case value {
    Some(value) -> [#(name, encode(value))]
    None -> []
  }
}

fn generated() -> qcheck.Generator(Generated) {
  let words = pick(["hello", "é", "日本 ", "line\nbreak", "\"quoted\""])
  let maybe_words = pick(["", "look", "日本"])
  let images =
    qcheck.generic_list(
      pick([
        #("image/png", "iVBORw0KGgo="),
        #("image/jpeg", "/9j/4AAQ"),
        #("image/webp", "UklGRg=="),
      ]),
      qcheck.bounded_int(0, 2),
    )
  let id = pick(["c1", "c2", "provider/id:1"])
  let call =
    qcheck.map3(
      id,
      pick(["lookup", "python"]),
      pick(["{}", "{\"id\":\"a\"}", "{\"n\":[1,2.5,null]}"]),
      Call,
    )
  let turn =
    qcheck.from_generators(qcheck.map(words, Said), [
      qcheck.map(words, Answered),
      qcheck.map2(maybe_words, images, Showed),
      qcheck.map3(id, words, images, Returned),
      qcheck.map2(
        maybe_words,
        qcheck.generic_list(call, qcheck.bounded_int(0, 2)),
        Replayed,
      ),
    ])
  use model <- qcheck.bind(
    pick(["meta.llama3-3-70b-instruct-v1:0", "amazon.nova-pro-v1:0"]),
  )
  use instructions <- qcheck.bind(
    qcheck.option_from(pick(["", "be precise", "précis"])),
  )
  use turns <- qcheck.bind(qcheck.generic_list(turn, qcheck.bounded_int(1, 5)))
  use tools <- qcheck.bind(
    pick([[], [#("lookup", False)], [#("lookup", True), #("python", False)]]),
  )
  use #(temperature, top_p) <- qcheck.bind(qcheck.tuple2(
    qcheck.option_from(pick([0.0, 0.5, 1.0])),
    qcheck.option_from(pick([0.0, 0.9, 1.0])),
  ))
  use #(stop, max) <- qcheck.bind(qcheck.tuple2(
    pick([[], ["END"], ["a", "b"]]),
    qcheck.option_from(qcheck.bounded_int(1, 4096)),
  ))
  // Forcing a tool is documented only for Claude and Nova.
  let choices = case tools, model {
    [], _ -> [None, Some(types.AutoTool), Some(types.NoTool)]
    _, "amazon.nova-pro-v1:0" -> [
      None,
      Some(types.AutoTool),
      Some(types.NoTool),
      Some(types.AnyTool),
      Some(types.NamedTool("lookup")),
    ]
    _, _ -> [None, Some(types.AutoTool), Some(types.NoTool)]
  }
  use choice <- qcheck.map(pick(choices))
  Generated(
    model,
    instructions,
    turns,
    tools,
    temperature,
    top_p,
    stop,
    max,
    choice,
  )
}

fn pick(values: List(a)) -> qcheck.Generator(a) {
  let assert [first, ..rest] = values
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}

pub fn bearer_requests_send_one_json_content_type_test() -> Nil {
  let auth = messages.Bearer("fixture")
  let claude =
    types.Request(..request(), model: "anthropic.claude-sonnet-4-20250514-v1:0")
  let assert Ok(invoke) = messages.encode(auth, endpoint, 0, claude)
  let assert Ok(converse) = wire.encode(auth, endpoint, 0, request())
  list.each([invoke, converse], fn(exchange) {
    assert list.filter(exchange.headers, fn(pair) { pair.0 == "content-type" })
      == [#("content-type", "application/json")]
  })
}
