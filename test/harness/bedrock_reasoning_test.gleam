// AWS-only endpoint policy prevents a fake-provider E2E from inspecting these
// signed native requests. Pure tests verify model-specific fields on both
// operations, conservative ARN identity, and unchanged default/replay bytes.

import albedo/harness/extensions/bedrock/converse_stream
import albedo/harness/extensions/bedrock/converse_wire
import albedo/harness/extensions/bedrock/reasoning
import albedo/harness/extensions/bedrock/wire
import albedo/openai_api/types
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/string_tree

const endpoint = "https://bedrock-runtime.us-east-1.amazonaws.com"

fn request(model: String, effort: String) -> types.Request {
  types.Request(
    model,
    Some("be precise"),
    [types.User("hello")],
    [],
    Some(100),
    types.Options(..types.defaults, effort: Some(effort)),
  )
}

fn encoded(request: types.Request, streaming: Bool) -> String {
  let assert Ok(exchange) =
    converse_wire.encode_for_operation(
      wire.Bearer("fixture"),
      endpoint,
      0,
      request,
      streaming,
    )
  string_tree.to_string(exchange.body)
}

fn body(request: types.Request, streaming: Bool) -> Dynamic {
  let assert Ok(value) = json.parse(encoded(request, streaming), decode.dynamic)
  value
}

fn at(value: Dynamic, path: List(String), decoder: decode.Decoder(a)) -> a {
  let assert Ok(value) = decode.run(value, decode.at(path, decoder))
  value
}

fn missing(value: Dynamic, path: List(String)) -> Nil {
  let assert Error(_) = decode.run(value, decode.at(path, decode.dynamic))
  Nil
}

pub fn model_specific_low_medium_high_both_operations_test() -> Nil {
  list.each([True, False], fn(streaming) {
    list.each(["low", "medium", "high"], fn(level) {
      list.each(
        [
          "anthropic.claude-opus-4-6-v1",
          "global.anthropic.claude-sonnet-4-6",
          "us.anthropic.claude-opus-4-7",
          "us-gov.anthropic.claude-opus-4-8",
          "global.anthropic.claude-opus-5",
          "global.anthropic.claude-sonnet-5",
          "global.anthropic.claude-opus-5-5",
          "global.anthropic.claude-sonnet-5-5",
          "jp.anthropic.claude-haiku-5-5",
          "us.anthropic.claude-fable-5",
          "global.anthropic.claude-fable-5-1",
          "global.anthropic.claude-mythos-5-1",
        ],
        fn(model) {
          let value = body(request(model, level), streaming)
          assert at(
              value,
              ["additionalModelRequestFields", "thinking", "type"],
              decode.string,
            )
            == "adaptive"
          assert at(
              value,
              ["additionalModelRequestFields", "output_config", "effort"],
              decode.string,
            )
            == level
          missing(value, [
            "additionalModelRequestFields",
            "thinking",
            "budget_tokens",
          ])
          missing(value, ["additionalModelRequestFields", "anthropic_beta"])
        },
      )
      let opus45 =
        body(
          request("us.anthropic.claude-opus-4-5-20251101-v1:0", level),
          streaming,
        )
      assert at(
          opus45,
          ["additionalModelRequestFields", "output_config", "effort"],
          decode.string,
        )
        == level
      assert at(
          opus45,
          ["additionalModelRequestFields", "anthropic_beta"],
          decode.list(decode.string),
        )
        == ["effort-2025-11-24"]
      missing(opus45, ["additionalModelRequestFields", "thinking"])
      let nova = body(request("us.amazon.nova-2-lite-v1:0", level), streaming)
      assert at(
          nova,
          ["additionalModelRequestFields", "reasoningConfig", "type"],
          decode.string,
        )
        == "enabled"
      assert at(
          nova,
          [
            "additionalModelRequestFields",
            "reasoningConfig",
            "maxReasoningEffort",
          ],
          decode.string,
        )
        == level
      list.each(
        [
          "openai.gpt-oss-20b-1:0",
          "openai.gpt-oss-120b-1:0",
          "us-gov.openai.gpt-oss-120b-1:0",
        ],
        fn(model) {
          let oss = body(request(model, level), streaming)
          assert at(
              oss,
              ["additionalModelRequestFields", "reasoning_effort"],
              decode.string,
            )
            == level
        },
      )
    })
  })
}

pub fn levels_are_exact_and_max_is_not_a_budget_alias_test() -> Nil {
  list.each([True, False], fn(streaming) {
    list.each(["max", "xhigh"], fn(level) {
      let value = body(request("anthropic.claude-opus-4-7", level), streaming)
      assert at(
          value,
          ["additionalModelRequestFields", "output_config", "effort"],
          decode.string,
        )
        == level
    })
    let value = body(request("anthropic.claude-opus-4-6-v1", "max"), streaming)
    assert at(
        value,
        ["additionalModelRequestFields", "output_config", "effort"],
        decode.string,
      )
      == "max"
    list.each(
      [
        "",
        "minimal",
        "auto",
        "adaptive",
        "none",
        "HIGH",
        " high",
        "ultra",
        "garbage",
      ],
      fn(level) {
        let assert Error(types.Unsupported(_)) =
          converse_wire.encode_for_operation(
            wire.Bearer("fixture"),
            endpoint,
            0,
            request("anthropic.claude-opus-4-7", level),
            streaming,
          )
        Nil
      },
    )
    list.each(
      [
        #("amazon.nova-2-lite-v1:0", "max"),
        #("openai.gpt-oss-20b-1:0", "xhigh"),
        #("anthropic.claude-opus-4-5-20251101-v1:0", "max"),
        #("anthropic.claude-opus-4-6-v1", "xhigh"),
      ],
      fn(pair) {
        let assert Error(types.Unsupported(_)) =
          converse_wire.encode_for_operation(
            wire.Bearer("fixture"),
            endpoint,
            0,
            request(pair.0, pair.1),
            streaming,
          )
        Nil
      },
    )
  })
}

pub fn unknown_budget_only_or_opaque_models_do_not_guess_test() -> Nil {
  list.each(
    [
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
      "us.openai.gpt-oss-120b-1:0",
      "au.amazon.nova-2-lite-v1:0",
      "vendor/anthropic.claude-opus-4-6-v1",
      "arn:aws:bedrock:us-east-1:123456789012:application-inference-profile/anthropic.claude-opus-4-6-v1",
      "arn:aws:bedrock:us-east-1:123456789012:custom-model/anthropic.claude-opus-4-6-v1",
      "arn:aws:bedrock:us-east-1:123456789012:inference-profile/opaque",
      "arn:aws:bedrock:us-east-1:123456789012:foundation-model/anthropic.claude-opus-4-6-v1",
      "arn:aws:bedrock:us-east-1::foundation-model/us.anthropic.claude-opus-4-6-v1",
      "arn:aws:bedrock:us-east-1:invalid:inference-profile/us.anthropic.claude-opus-4-6-v1",
      "arn:aws:bedrock:us-east-1:123456789012:inference-profile/us.anthropic.claude-opus-4-6-v1/extra",
      "arn:aws:sagemaker:us-east-1:123456789012:inference-profile/us.anthropic.claude-opus-4-6-v1",
    ],
    fn(model) {
      assert reasoning.efforts(model) == []
      list.each([True, False], fn(streaming) {
        let assert Error(types.Unsupported(_)) =
          converse_wire.encode_for_operation(
            wire.Bearer("fixture"),
            endpoint,
            0,
            request(model, "high"),
            streaming,
          )
        Nil
      })
    },
  )
}

pub fn documented_arn_identity_preserves_original_signed_path_test() -> Nil {
  list.each(
    [
      "arn:aws:bedrock:us-east-1::foundation-model/anthropic.claude-opus-4-6-v1",
      "arn:aws:bedrock:us-east-1:123456789012:inference-profile/us.anthropic.claude-opus-4-6-v1",
      "arn:aws:bedrock:us-east-1::foundation-model/openai.gpt-oss-120b-1:0",
      "arn:aws-us-gov:bedrock:us-gov-west-1::foundation-model/anthropic.claude-opus-4-8",
      "arn:aws-us-gov:bedrock:us-gov-west-1:123456789012:inference-profile/us-gov.anthropic.claude-opus-4-8",
    ],
    fn(model) {
      assert reasoning.efforts(model) != []
      list.each([True, False], fn(streaming) {
        let assert Ok(exchange) =
          converse_wire.encode_for_operation(
            wire.Bearer("fixture"),
            endpoint,
            0,
            request(model, "medium"),
            streaming,
          )
        assert exchange.url
          == endpoint
          <> case streaming {
            True -> converse_wire.model_path(model)
            False ->
              string.replace(
                converse_wire.model_path(model),
                "/converse-stream",
                "/converse",
              )
          }
      })
    },
  )
}

fn fable_model_identities(base: String) -> List(String) {
  [
    base,
    "us." <> base,
    "global." <> base,
    "arn:aws:bedrock:us-east-1::foundation-model/" <> base,
    "arn:aws:bedrock:us-east-1:123456789012:inference-profile/us." <> base,
    "arn:aws:bedrock:us-west-2:123456789012:inference-profile/global." <> base,
  ]
}

pub fn fable_mythos_documented_sampling_is_preserved_both_operations_test() -> Nil {
  list.each(
    [
      "anthropic.claude-fable-5",
      "anthropic.claude-fable-5-1",
      "anthropic.claude-mythos-5-1",
    ],
    fn(base) {
      list.each(fable_model_identities(base), fn(model) {
        list.each([True, False], fn(streaming) {
          list.each(
            [
              types.Options(..types.defaults, temperature: Some(1.0)),
              types.Options(..types.defaults, top_p: Some(0.99)),
            ],
            fn(options) {
              let value =
                body(
                  types.Request(
                    ..request(model, "low"),
                    options: types.Options(..options, effort: Some("low")),
                  ),
                  streaming,
                )
              case options.temperature {
                Some(t) -> {
                  assert at(
                      value,
                      ["inferenceConfig", "temperature"],
                      decode.float,
                    )
                    == t
                  missing(value, ["inferenceConfig", "topP"])
                }
                None -> {
                  assert at(value, ["inferenceConfig", "topP"], decode.float)
                    == 0.99
                  missing(value, ["inferenceConfig", "temperature"])
                }
              }
              assert at(
                  value,
                  ["additionalModelRequestFields", "thinking", "type"],
                  decode.string,
                )
                == "adaptive"
              assert at(
                  value,
                  ["additionalModelRequestFields", "output_config", "effort"],
                  decode.string,
                )
                == "low"
            },
          )
        })
      })
    },
  )
}

pub fn fable5_top_p_interval_preserves_exact_value_both_operations_test() -> Nil {
  list.each(fable_model_identities("anthropic.claude-fable-5"), fn(model) {
    list.each([True, False], fn(streaming) {
      let value =
        body(
          types.Request(
            ..request(model, "medium"),
            options: types.Options(
              ..types.defaults,
              effort: Some("medium"),
              top_p: Some(0.995),
            ),
          ),
          streaming,
        )
      assert at(value, ["inferenceConfig", "topP"], decode.float) == 0.995
      missing(value, ["inferenceConfig", "temperature"])
    })
  })
}

pub fn fable5_does_not_inherit_51_sampling_mutual_exclusion_test() -> Nil {
  list.each(fable_model_identities("anthropic.claude-fable-5"), fn(model) {
    list.each([True, False], fn(streaming) {
      let value =
        body(
          types.Request(
            ..request(model, "medium"),
            options: types.Options(
              ..types.defaults,
              effort: Some("medium"),
              temperature: Some(1.0),
              top_p: Some(0.995),
            ),
          ),
          streaming,
        )
      assert at(value, ["inferenceConfig", "temperature"], decode.float) == 1.0
      assert at(value, ["inferenceConfig", "topP"], decode.float) == 0.995
    })
  })
}

pub fn fable_mythos_invalid_sampling_and_forced_tools_fail_both_operations_test() -> Nil {
  list.each(
    [
      "anthropic.claude-fable-5",
      "anthropic.claude-fable-5-1",
      "anthropic.claude-mythos-5-1",
    ],
    fn(base) {
      let invalid = [
        types.Options(..types.defaults, temperature: Some(0.7)),
        types.Options(..types.defaults, temperature: Some(0.99)),
        types.Options(..types.defaults, top_p: Some(0.989)),
        types.Options(..types.defaults, top_p: Some(1.0)),
        types.Options(..types.defaults, tool_choice: Some(types.AnyTool)),
        types.Options(
          ..types.defaults,
          tool_choice: Some(types.NamedTool("lookup")),
        ),
      ]
      let invalid = case base {
        "anthropic.claude-fable-5" -> invalid
        _ ->
          list.append(invalid, [
            types.Options(..types.defaults, top_p: Some(0.995)),
            types.Options(
              ..types.defaults,
              temperature: Some(1.0),
              top_p: Some(0.99),
            ),
          ])
      }
      list.each(fable_model_identities(base), fn(model) {
        list.each([True, False], fn(streaming) {
          list.each(invalid, fn(options) {
            let assert Error(types.InvalidRequest(_)) =
              converse_wire.encode_for_operation(
                wire.Bearer("fixture"),
                endpoint,
                0,
                types.Request(
                  ..request(model, "low"),
                  tools: [
                    types.Tool(
                      "lookup",
                      "Find item",
                      json.object([#("type", json.string("object"))]),
                      False,
                    ),
                  ],
                  options: types.Options(..options, effort: Some("low")),
                ),
                streaming,
              )
            Nil
          })
        })
      })
    },
  )
}

pub fn malformed_arn_regions_have_no_effort_mapping_both_operations_test() -> Nil {
  list.each(
    [
      "",
      "!",
      "US-EAST-1",
      "us_east_1",
      "us.east.1",
      "é",
      "aaaaaaaaaaaaaaaaaaaaa",
    ],
    fn(region) {
      list.each(
        [
          "arn:aws:bedrock:"
            <> region
            <> "::foundation-model/anthropic.claude-opus-4-6-v1",
          "arn:aws:bedrock:"
            <> region
            <> ":123456789012:inference-profile/us.anthropic.claude-opus-4-6-v1",
        ],
        fn(model) {
          assert reasoning.efforts(model) == []
          list.each([True, False], fn(streaming) {
            let assert Error(types.Unsupported(_)) =
              converse_wire.encode_for_operation(
                wire.Bearer("fixture"),
                endpoint,
                0,
                request(model, "low"),
                streaming,
              )
            Nil
          })
        },
      )
    },
  )
}

pub fn arn_region_grammar_is_not_an_availability_lookup_test() -> Nil {
  list.each(["a", "0", "-", "aaaaaaaaaaaaaaaaaaaa"], fn(region) {
    list.each(
      [
        "arn:aws:bedrock:"
          <> region
          <> "::foundation-model/anthropic.claude-opus-4-6-v1",
        "arn:aws:bedrock:"
          <> region
          <> ":123456789012:inference-profile/us.anthropic.claude-opus-4-6-v1",
      ],
      fn(model) {
        assert reasoning.efforts(model) == ["low", "medium", "high", "max"]
        list.each([True, False], fn(streaming) {
          let assert Ok(_) =
            converse_wire.encode_for_operation(
              wire.Bearer("fixture"),
              endpoint,
              0,
              request(model, "low"),
              streaming,
            )
          Nil
        })
      },
    )
  })
}

pub fn conflicting_controls_fail_and_compatible_sampling_is_preserved_test() -> Nil {
  list.each(
    [
      types.Options(..types.defaults, temperature: Some(1.0)),
      types.Options(..types.defaults, top_p: Some(0.9)),
      types.Options(..types.defaults, tool_choice: Some(types.AnyTool)),
      types.Options(
        ..types.defaults,
        tool_choice: Some(types.NamedTool("lookup")),
      ),
    ],
    fn(options) {
      let assert Error(types.InvalidRequest(_)) =
        converse_wire.encode_body(
          types.Request(
            ..request("anthropic.claude-opus-4-6-v1", "low"),
            options: types.Options(..options, effort: Some("low")),
          ),
        )
      Nil
    },
  )
  list.each(
    [
      types.Options(..types.defaults, temperature: Some(0.7)),
      types.Options(..types.defaults, top_p: Some(0.9)),
    ],
    fn(options) {
      let assert Error(types.InvalidRequest(_)) =
        converse_wire.encode_body(
          types.Request(
            ..request("amazon.nova-2-lite-v1:0", "high"),
            options: types.Options(..options, effort: Some("high")),
          ),
        )
      Nil
    },
  )
  list.each(["low", "medium"], fn(level) {
    let value =
      body(
        types.Request(
          ..request("amazon.nova-2-lite-v1:0", level),
          options: types.Options(
            ..types.defaults,
            effort: Some(level),
            temperature: Some(0.7),
            top_p: Some(0.9),
          ),
        ),
        True,
      )
    assert at(value, ["inferenceConfig", "temperature"], decode.float) == 0.7
    assert at(value, ["inferenceConfig", "topP"], decode.float) == 0.9
  })
}

pub fn absent_effort_is_byte_exact_for_every_family_test() -> Nil {
  list.each(
    [
      "anthropic.claude-opus-4-6-v1",
      "anthropic.claude-opus-4-5-20251101-v1:0",
      "amazon.nova-2-lite-v1:0",
      "openai.gpt-oss-120b-1:0",
      "anthropic.claude-fable-5",
      "anthropic.claude-fable-5-1",
      "anthropic.claude-mythos-5-1",
      "arn:aws:bedrock:US-EAST-1::foundation-model/anthropic.claude-opus-4-6-v1",
      "unknown-model",
    ],
    fn(model) {
      let req = types.Request(..request(model, "high"), options: types.defaults)
      let assert Ok(None) = reasoning.additional_fields(req)
      list.each([True, False], fn(streaming) {
        assert encoded(req, streaming)
          == "{\"system\":[{\"text\":\"be precise\"}],\"messages\":[{\"role\":\"user\",\"content\":[{\"text\":\"hello\"}]}],\"inferenceConfig\":{\"maxTokens\":100}}"
      })
    },
  )
}

pub fn absent_effort_preserves_sampling_bytes_without_new_validation_test() -> Nil {
  list.each(
    list.append(fable_model_identities("anthropic.claude-fable-5"), [
      "anthropic.claude-fable-5-1",
      "anthropic.claude-mythos-5-1",
      "arn:aws:bedrock:US-EAST-1::foundation-model/anthropic.claude-opus-4-6-v1",
    ]),
    fn(model) {
      let req =
        types.Request(
          ..request(model, "low"),
          options: types.Options(
            ..types.defaults,
            temperature: Some(0.7),
            top_p: Some(0.9),
          ),
        )
      let assert Ok(None) = reasoning.additional_fields(req)
      list.each([True, False], fn(streaming) {
        assert encoded(req, streaming)
          == "{\"system\":[{\"text\":\"be precise\"}],\"messages\":[{\"role\":\"user\",\"content\":[{\"text\":\"hello\"}]}],\"inferenceConfig\":{\"topP\":0.9,\"temperature\":0.7,\"maxTokens\":100}}"
      })
    },
  )
}

pub fn effort_changes_preserve_native_replay_and_cross_model_guard_test() -> Nil {
  let model = "anthropic.claude-opus-4-6-v1"
  let assert Ok(turn) =
    converse_stream.decode_response_for_model(
      model,
      "{\"output\":{\"message\":{\"role\":\"assistant\",\"content\":[{\"reasoningContent\":{\"reasoningText\":{\"text\":\"hmm\",\"signature\":\"signed\",\"future\":{\"v\":3}},\"vendor\":\"opaque\"}},{\"toolUse\":{\"toolUseId\":\"c\",\"name\":\"lookup\",\"input\":{\"q\":1},\"future\":\"keep\"}}]}},\"stopReason\":\"tool_use\",\"usage\":{\"inputTokens\":1,\"outputTokens\":2}}",
    )
  let input = [types.User("go"), ..list.map(turn.output, types.Replay)]
  let plain =
    body(
      types.Request(
        ..request(model, "low"),
        input: input,
        options: types.defaults,
      ),
      True,
    )
  list.each(["low", "high", "max"], fn(level) {
    let value = body(types.Request(..request(model, level), input: input), True)
    assert at(value, ["messages"], decode.dynamic)
      == at(plain, ["messages"], decode.dynamic)
  })
  let assert Error(types.InvalidRequest(_)) =
    converse_wire.encode_body(
      types.Request(
        ..request("anthropic.claude-sonnet-4-6", "high"),
        input: input,
      ),
    )
  Nil
}

pub fn effort_keeps_original_tool_schema_and_cache_controls_test() -> Nil {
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
  let req =
    types.Request(..request("anthropic.claude-opus-4-6-v1", "medium"), tools: [
      types.Tool("lookup", "Find item", schema, True),
    ])
  let assert Ok(original) = json.parse(json.to_string(schema), decode.dynamic)
  list.each([True, False], fn(streaming) {
    let value = body(req, streaming)
    let plain = body(types.Request(..req, options: types.defaults), streaming)
    assert at(value, ["toolConfig"], decode.dynamic)
      == at(plain, ["toolConfig"], decode.dynamic)
    let assert [tool] =
      at(value, ["toolConfig", "tools"], decode.list(decode.dynamic))
    assert at(tool, ["toolSpec", "inputSchema", "json"], decode.dynamic)
      == original
    missing(tool, ["toolSpec", "strict"])
    missing(value, ["system", "cachePoint"])
  })
}
