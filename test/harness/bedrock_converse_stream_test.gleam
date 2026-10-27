// The generic SSE E2E fake cannot exercise Converse's stop-before-metadata
// order and durable signatures. Protocol-level fixtures catch incomplete
// stream success and prevent partial tool execution, without AWS or auth.

import albedo/harness/extensions/bedrock/converse_stream
import albedo/harness/extensions/bedrock/converse_wire
import albedo/openai_api/stream as reducer
import albedo/openai_api/types
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string_tree

fn feed(events: List(String)) -> reducer.Reducer {
  list.fold(events, converse_stream.reducer(), fn(state, event) {
    let assert Ok(#(next, _, None)) = state.feed(event)
    next
  })
}

fn finish(events: List(String)) -> types.Turn {
  let assert Ok(turn) = feed(events).finish()
  turn
}

pub fn text_waits_for_metadata_and_eof_and_reports_usage_test() -> Nil {
  let state =
    feed([
      "{\"messageStart\":{\"role\":\"assistant\"}}",
      "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"text\":\"hello \"}}}",
      "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"text\":\"world\"}}}",
      "{\"contentBlockStop\":{\"contentBlockIndex\":0}}",
      "{\"messageStop\":{\"stopReason\":\"end_turn\"}}",
    ])
  assert state.finish() == Error(types.UnexpectedEnd)
  let assert Ok(#(state, [types.Metered(usage, Some(15))], None)) =
    state.feed(
      "{\"metadata\":{\"usage\":{\"inputTokens\":10,\"outputTokens\":5,\"totalTokens\":15,\"cacheReadInputTokens\":2,\"cacheWriteInputTokens\":3}}}",
    )
  assert usage == types.Usage(15, 5, Some(2), Some(3), None, None, None)
  let assert Ok(turn) = state.finish()
  assert turn.finish == types.Complete
  assert turn.usage == Some(usage)
  assert turn.tool_calls == []
  let assert [item] = turn.output
  let assert Ok(text) =
    types.inspect_item(
      item,
      decode.field("content", decode.string, decode.success),
    )
  assert text == "hello world"
  Nil
}

pub fn two_tools_keep_ids_complete_arguments_and_native_indices_test() -> Nil {
  let turn =
    finish([
      "{\"messageStart\":{\"role\":\"assistant\"}}",
      "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"text\":\"looking\"}}}",
      "{\"contentBlockStop\":{\"contentBlockIndex\":0}}",
      "{\"contentBlockStart\":{\"contentBlockIndex\":1,\"start\":{\"toolUse\":{\"toolUseId\":\"model/tool:1\",\"name\":\"lookup\"}}}}",
      "{\"contentBlockDelta\":{\"contentBlockIndex\":1,\"delta\":{\"toolUse\":{\"input\":\"{\\\"id\\\":\"}}}}",
      "{\"contentBlockDelta\":{\"contentBlockIndex\":1,\"delta\":{\"toolUse\":{\"input\":\"\\\"a\\\"}\"}}}}",
      "{\"contentBlockStop\":{\"contentBlockIndex\":1}}",
      "{\"contentBlockStart\":{\"contentBlockIndex\":2,\"start\":{\"toolUse\":{\"toolUseId\":\"model/tool:2\",\"name\":\"lookup\"}}}}",
      "{\"contentBlockDelta\":{\"contentBlockIndex\":2,\"delta\":{\"toolUse\":{\"input\":\"{\\\"id\\\":\\\"b\\\"}\"}}}}",
      "{\"contentBlockStop\":{\"contentBlockIndex\":2}}",
      "{\"messageStop\":{\"stopReason\":\"tool_use\"}}",
      "{\"metadata\":{\"usage\":{\"inputTokens\":10,\"outputTokens\":5,\"totalTokens\":15,\"cacheReadInputTokens\":2,\"cacheWriteInputTokens\":3}}}",
    ])
  assert turn.finish == types.ToolCalls
  assert turn.tool_calls
    == [
      types.ToolCall("model/tool:1", "lookup", "{\"id\":\"a\"}"),
      types.ToolCall("model/tool:2", "lookup", "{\"id\":\"b\"}"),
    ]
  assert turn.call_indices == [#("model/tool:1", 1), #("model/tool:2", 2)]
  // Durable restart roundtrip, followed by both outputs, stays native.
  let input =
    list.append(list.map(turn.output, types.Replay), [
      types.ToolOutput("model/tool:1", "A", []),
      types.ToolOutput("model/tool:2", "B", []),
    ])
  let request =
    types.Request(
      "amazon.nova-pro-v1:0",
      None,
      [types.User("go"), ..input],
      [],
      Some(100),
      types.defaults,
    )
  let assert Ok(body) = converse_wire.encode_body(request)
  let assert Ok(messages) =
    json.parse(
      string_tree.to_string(body),
      decode.field("messages", decode.list(decode.dynamic), decode.success),
    )
  let assert [_, _, result] = messages
  let assert Ok(results) =
    decode.run(
      result,
      decode.field("content", decode.list(decode.dynamic), decode.success),
    )
  assert list.length(results) == 2
  Nil
}

pub fn malformed_tool_arguments_and_duplicate_ids_are_not_proposals_test() -> Nil {
  let state =
    feed([
      "{\"messageStart\":{\"role\":\"assistant\"}}",
      "{\"contentBlockStart\":{\"contentBlockIndex\":0,\"start\":{\"toolUse\":{\"toolUseId\":\"id\",\"name\":\"lookup\"}}}}",
      "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"toolUse\":{\"input\":\"{broken\"}}}}",
      "{\"contentBlockStop\":{\"contentBlockIndex\":0}}",
      "{\"messageStop\":{\"stopReason\":\"tool_use\"}}",
      "{\"metadata\":{\"usage\":{\"inputTokens\":10,\"outputTokens\":5,\"totalTokens\":15,\"cacheReadInputTokens\":2,\"cacheWriteInputTokens\":3}}}",
    ])
  let assert Error(types.InvalidEvent(_)) = state.finish()
  let state =
    feed([
      "{\"messageStart\":{\"role\":\"assistant\"}}",
      "{\"contentBlockStart\":{\"contentBlockIndex\":0,\"start\":{\"toolUse\":{\"toolUseId\":\"id\",\"name\":\"lookup\"}}}}",
      "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"toolUse\":{\"input\":\"{}\"}}}}",
      "{\"contentBlockStop\":{\"contentBlockIndex\":0}}",
      "{\"contentBlockStart\":{\"contentBlockIndex\":1,\"start\":{\"toolUse\":{\"toolUseId\":\"id\",\"name\":\"lookup\"}}}}",
      "{\"contentBlockDelta\":{\"contentBlockIndex\":1,\"delta\":{\"toolUse\":{\"input\":\"{}\"}}}}",
      "{\"contentBlockStop\":{\"contentBlockIndex\":1}}",
      "{\"messageStop\":{\"stopReason\":\"tool_use\"}}",
      "{\"metadata\":{\"usage\":{\"inputTokens\":10,\"outputTokens\":5,\"totalTokens\":15,\"cacheReadInputTokens\":2,\"cacheWriteInputTokens\":3}}}",
    ])
  let assert Error(types.InvalidEvent(_)) = state.finish()
  Nil
}

pub fn partial_eof_and_late_provider_errors_never_return_turn_test() -> Nil {
  let state =
    feed([
      "{\"messageStart\":{\"role\":\"assistant\"}}",
      "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"text\":\"partial\"}}}",
    ])
  assert state.finish() == Error(types.UnexpectedEnd)
  let assert Error(types.ProviderError("modelStreamErrorException: failed")) =
    state.feed("{\"modelStreamErrorException\":{\"message\":\"failed\"}}")
  let complete =
    feed([
      "{\"messageStart\":{\"role\":\"assistant\"}}",
      "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"text\":\"hi\"}}}",
      "{\"contentBlockStop\":{\"contentBlockIndex\":0}}",
      "{\"messageStop\":{\"stopReason\":\"end_turn\"}}",
      "{\"metadata\":{\"usage\":{\"inputTokens\":10,\"outputTokens\":5,\"totalTokens\":15,\"cacheReadInputTokens\":2,\"cacheWriteInputTokens\":3}}}",
    ])
  let assert Error(types.ProviderError("internalServerException: failed")) =
    complete.feed("{\"internalServerException\":{\"message\":\"failed\"}}")
  Nil
}

pub fn ordering_union_and_unknown_protocol_fail_closed_test() -> Nil {
  let assert Error(types.InvalidEvent(_)) =
    converse_stream.reducer().feed(
      "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"text\":\"hi\"}}}",
    )
  let state = feed(["{\"messageStart\":{\"role\":\"assistant\"}}"])
  let assert Error(types.InvalidEvent(_)) =
    state.feed(
      "{\"metadata\":{\"usage\":{\"inputTokens\":10,\"outputTokens\":5,\"totalTokens\":15,\"cacheReadInputTokens\":2,\"cacheWriteInputTokens\":3}}}",
    )
  let assert Error(types.InvalidEvent(_)) =
    state.feed("{\"messageStart\":{\"role\":\"assistant\"}}")
  let assert Error(types.Unsupported(_)) = state.feed("{\"futureEvent\":{}}")
  let assert Error(types.InvalidEvent(_)) =
    state.feed(
      "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"text\":\"x\",\"toolUse\":{\"input\":\"{}\"}}}}",
    )
  let state =
    feed([
      "{\"messageStart\":{\"role\":\"assistant\"}}",
      "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"text\":\"hi\"}}}",
      "{\"contentBlockStop\":{\"contentBlockIndex\":0}}",
    ])
  let assert Error(types.InvalidEvent(_)) =
    state.feed(
      "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"text\":\"hi\"}}}",
    )
  let state =
    feed([
      "{\"messageStart\":{\"role\":\"assistant\"}}",
      "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"text\":\"hi\"}}}",
    ])
  let assert Error(types.InvalidEvent(_)) =
    state.feed("{\"messageStop\":{\"stopReason\":\"end_turn\"}}")
  Nil
}

pub fn reasoning_signature_opaque_and_redacted_binary_survive_restart_test() -> Nil {
  let state = converse_stream.reducer_for_model("deepseek.r1-v1:0")
  let assert Ok(#(state, [], None)) =
    state.feed("{\"messageStart\":{\"role\":\"assistant\"}}")
  let assert Ok(#(state, [types.ThinkingDelta("hmm")], None)) =
    state.feed(
      "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"reasoningContent\":{\"text\":\"hmm\",\"vendor\":{\"v\":3}}}}}",
    )
  let state =
    list.fold(
      [
        "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"reasoningContent\":{\"signature\":\"sig-part-1\"}}}}",
        "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"reasoningContent\":{\"signature\":\"/part-2\"}}}}",
        "{\"contentBlockStop\":{\"contentBlockIndex\":0}}",
        "{\"contentBlockDelta\":{\"contentBlockIndex\":1,\"delta\":{\"reasoningContent\":{\"redactedContent\":\"AQI=\"}}}}",
        "{\"contentBlockDelta\":{\"contentBlockIndex\":1,\"delta\":{\"reasoningContent\":{\"redactedContent\":\"AwQ=\"}}}}",
        "{\"contentBlockStop\":{\"contentBlockIndex\":1}}",
        "{\"contentBlockDelta\":{\"contentBlockIndex\":2,\"delta\":{\"text\":\"answer\"}}}",
        "{\"contentBlockStop\":{\"contentBlockIndex\":2}}",
        "{\"messageStop\":{\"stopReason\":\"end_turn\"}}",
        "{\"metadata\":{\"usage\":{\"inputTokens\":10,\"outputTokens\":5,\"totalTokens\":15,\"cacheReadInputTokens\":2,\"cacheWriteInputTokens\":3}}}",
      ],
      state,
      fn(state, event) {
        let assert Ok(#(state, _, None)) = state.feed(event)
        state
      },
    )
  let assert Ok(turn) = state.finish()
  let assert [item] = turn.output
  let assert Ok(details) =
    types.inspect_item(
      item,
      decode.field(
        "reasoning_details",
        decode.list(decode.dynamic),
        decode.success,
      ),
    )
  let assert [detail] = details
  let assert Ok(blocks) =
    decode.run(
      detail,
      decode.field("blocks", decode.list(decode.dynamic), decode.success),
    )
  let assert [thought, redacted, _] = blocks
  let assert Ok(signature) =
    decode.run(
      thought,
      decode.at(
        ["reasoningContent", "reasoningText", "signature"],
        decode.string,
      ),
    )
  assert signature == "sig-part-1/part-2"
  let assert Ok(opaque_value) =
    decode.run(
      thought,
      decode.at(["reasoningContent", "vendor", "v"], decode.int),
    )
  assert opaque_value == 3
  let assert Ok(redacted) =
    decode.run(
      redacted,
      decode.at(["reasoningContent", "redactedContent"], decode.string),
    )
  assert redacted == "AQIDBA=="
  // Serialize the item and decode it again, as the durable transcript does.
  let assert Ok(restored) =
    json.parse(
      json.to_string(types.replay_json(item)),
      types.replay_decoder(types.ChatCompletions),
    )
  let request =
    types.Request(
      "deepseek.r1-v1:0",
      None,
      [types.User("go"), types.Replay(restored)],
      [],
      Some(100),
      types.defaults,
    )
  let assert Ok(tree) = converse_wire.encode_body(request)
  let assert Ok(messages) =
    json.parse(
      string_tree.to_string(tree),
      decode.field("messages", decode.list(decode.dynamic), decode.success),
    )
  let assert [_, assistant] = messages
  let assert Ok(replayed) =
    decode.run(
      assistant,
      decode.field("content", decode.list(decode.dynamic), decode.success),
    )
  assert list.map(replayed, fn(b) { json.to_string(types.encode_value(b)) })
    == list.map(blocks, fn(b) { json.to_string(types.encode_value(b)) })
  Nil
}

pub fn finish_reasons_are_not_all_complete_test() -> Nil {
  list.each(
    [
      #("max_tokens", types.LengthLimit),
      #("guardrail_intervened", types.ContentFiltered),
      #("future_reason", types.OtherFinish("future_reason")),
    ],
    fn(pair) {
      let state =
        feed([
          "{\"messageStart\":{\"role\":\"assistant\"}}",
          "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"text\":\"hi\"}}}",
          "{\"contentBlockStop\":{\"contentBlockIndex\":0}}",
        ])
      let stop =
        json.to_string(
          json.object([
            #(
              "messageStop",
              json.object([#("stopReason", json.string(pair.0))]),
            ),
          ]),
        )
      let assert Ok(#(state, [], None)) = state.feed(stop)
      let assert Ok(#(state, _, None)) =
        state.feed(
          "{\"metadata\":{\"usage\":{\"inputTokens\":10,\"outputTokens\":5,\"totalTokens\":15,\"cacheReadInputTokens\":2,\"cacheWriteInputTokens\":3}}}",
        )
      let assert Ok(turn) = state.finish()
      assert turn.finish == pair.1
    },
  )
  Nil
}

pub fn conflicting_unknown_reasoning_fragments_are_refused_test() -> Nil {
  let state =
    feed([
      "{\"messageStart\":{\"role\":\"assistant\"}}",
      "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"reasoningContent\":{\"text\":\"hmm\",\"vendor\":{\"v\":3}}}}}",
    ])
  let assert Error(types.Unsupported(_)) =
    state.feed(
      "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"reasoningContent\":{\"vendor\":{\"v\":4}}}}}",
    )
  Nil
}

pub fn metadata_shape_and_negative_cache_usage_cannot_be_ignored_test() -> Nil {
  let state =
    feed([
      "{\"messageStart\":{\"role\":\"assistant\"}}",
      "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"text\":\"hi\"}}}",
      "{\"contentBlockStop\":{\"contentBlockIndex\":0}}",
      "{\"messageStop\":{\"stopReason\":\"end_turn\"}}",
    ])
  let assert Error(types.InvalidEvent(_)) =
    state.feed(
      "{\"metadata\":{\"usage\":{\"inputTokens\":1,\"outputTokens\":2,\"cacheReadInputTokens\":-1}}}",
    )
  let assert Error(types.InvalidEvent(_)) =
    state.feed(
      "{\"metadata\":{\"usage\":{\"inputTokens\":1,\"outputTokens\":2,\"totalTokens\":\"bad\"}}}",
    )
  let assert Error(types.InvalidEvent(_)) =
    state.feed("{\"metadata\":{\"usage\":{\"inputTokens\":1}}}")
  Nil
}

pub fn unknown_complete_blocks_are_durable_and_unknown_deltas_are_refused_test() -> Nil {
  let state = converse_stream.reducer_for_model("amazon.nova-pro-v1:0")
  let state =
    list.fold(
      [
        "{\"messageStart\":{\"role\":\"assistant\"}}",
        "{\"contentBlockStart\":{\"contentBlockIndex\":0,\"start\":{\"futureOpaque\":{\"bytes\":\"unchanged\",\"flags\":[1,2]}}}}",
        "{\"contentBlockStop\":{\"contentBlockIndex\":0}}",
        "{\"messageStop\":{\"stopReason\":\"end_turn\"}}",
        "{\"metadata\":{\"usage\":{\"inputTokens\":10,\"outputTokens\":5,\"totalTokens\":15,\"cacheReadInputTokens\":2,\"cacheWriteInputTokens\":3}}}",
      ],
      state,
      fn(s, event) {
        let assert Ok(#(s, _, None)) = s.feed(event)
        s
      },
    )
  let assert Ok(turn) = state.finish()
  let assert [item] = turn.output
  let assert Ok(details) =
    types.inspect_item(
      item,
      decode.field(
        "reasoning_details",
        decode.list(decode.dynamic),
        decode.success,
      ),
    )
  let assert [detail] = details
  let assert Ok(blocks) =
    decode.run(
      detail,
      decode.field("blocks", decode.list(decode.dynamic), decode.success),
    )
  let assert [block] = blocks
  let assert Ok(bytes) =
    decode.run(block, decode.at(["futureOpaque", "bytes"], decode.string))
  assert bytes == "unchanged"
  let state = feed(["{\"messageStart\":{\"role\":\"assistant\"}}"])
  let assert Error(types.Unsupported(_)) =
    state.feed(
      "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"futureOpaque\":{\"fragment\":\"x\"}}}}",
    )
  Nil
}

// Execute a complete disposable fixture. An event error prevents any Turn,
// even if the remaining fixture contains a valid stop and usage metadata.
fn run_native(events: List(String)) -> Result(types.Turn, types.Error) {
  use state <- result.try(
    list.try_fold(
      events,
      converse_stream.reducer_for_model("deepseek.r1-v1:0"),
      fn(state, event) {
        use #(next, _, turn) <- result.map(state.feed(event))
        assert turn == None
        next
      },
    ),
  )
  state.finish()
}

fn native_response(content: List(json.Json), stop: String) -> String {
  json.to_string(
    json.object([
      #(
        "output",
        json.object([
          #(
            "message",
            json.object([
              #("role", json.string("assistant")),
              #("content", json.preprocessed_array(content)),
            ]),
          ),
        ]),
      ),
      #("stopReason", json.string(stop)),
      #(
        "usage",
        json.object([
          #("inputTokens", json.int(1)),
          #("outputTokens", json.int(2)),
          #("totalTokens", json.int(3)),
        ]),
      ),
    ]),
  )
}

fn tool_start(fields: List(#(String, json.Json))) -> String {
  json.to_string(
    json.object([
      #(
        "contentBlockStart",
        json.object([
          #("contentBlockIndex", json.int(0)),
          #("start", json.object([#("toolUse", json.object(fields))])),
        ]),
      ),
    ]),
  )
}

fn reasoning_delta(fields: List(#(String, json.Json))) -> String {
  json.to_string(
    json.object([
      #(
        "contentBlockDelta",
        json.object([
          #("contentBlockIndex", json.int(0)),
          #("delta", json.object([#("reasoningContent", json.object(fields))])),
        ]),
      ),
    ]),
  )
}

fn reasoning_events(deltas: List(String)) -> List(String) {
  [
    "{\"messageStart\":{\"role\":\"assistant\"}}",
    ..list.append(deltas, [
      "{\"contentBlockStop\":{\"contentBlockIndex\":0}}",
      "{\"messageStop\":{\"stopReason\":\"end_turn\"}}",
      "{\"metadata\":{\"usage\":{\"inputTokens\":1,\"outputTokens\":2,\"totalTokens\":3}}}",
    ])
  ]
}

pub fn server_unknown_and_malformed_tool_types_never_propose_local_calls_test() -> Nil {
  list.each(
    [
      json.string("server_tool_use"),
      json.string("future_tool_use"),
      json.string(""),
      json.null(),
      json.int(3),
      json.object([]),
    ],
    fn(tool_type) {
      let fields = [
        #("toolUseId", json.string("id")),
        #("name", json.string("python")),
        #("type", tool_type),
      ]
      let assert Error(types.Unsupported(_)) =
        converse_stream.decode_response(native_response(
          [
            json.object([
              #(
                "toolUse",
                json.object([
                  #("input", json.object([#("code", json.string("print(1)"))])),
                  ..fields
                ]),
              ),
            ]),
          ],
          "tool_use",
        ))
      let assert Error(types.Unsupported(_)) =
        run_native([
          "{\"messageStart\":{\"role\":\"assistant\"}}",
          tool_start(fields),
          "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"toolUse\":{\"input\":\"{\\\"code\\\":\\\"print(1)\\\"}\"}}}}",
          "{\"contentBlockStop\":{\"contentBlockIndex\":0}}",
          "{\"messageStop\":{\"stopReason\":\"tool_use\"}}",
          "{\"metadata\":{\"usage\":{\"inputTokens\":1,\"outputTokens\":2,\"totalTokens\":3}}}",
        ])
    },
  )
  Nil
}

pub fn input_in_tool_start_cannot_collide_with_assembled_arguments_test() -> Nil {
  list.each(
    [
      json.object([#("code", json.string("wrong"))]),
      json.null(),
      json.string("wrong"),
    ],
    fn(input) {
      let assert Error(types.InvalidEvent(_)) =
        run_native([
          "{\"messageStart\":{\"role\":\"assistant\"}}",
          tool_start([
            #("toolUseId", json.string("id")),
            #("name", json.string("python")),
            #("input", input),
          ]),
          "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"toolUse\":{\"input\":\"{\\\"code\\\":\\\"right\\\"}\"}}}}",
          "{\"contentBlockStop\":{\"contentBlockIndex\":0}}",
          "{\"messageStop\":{\"stopReason\":\"tool_use\"}}",
          "{\"metadata\":{\"usage\":{\"inputTokens\":1,\"outputTokens\":2,\"totalTokens\":3}}}",
        ])
    },
  )
  Nil
}

pub fn reasoning_union_refuses_mixed_members_within_and_across_deltas_test() -> Nil {
  let text = #("text", json.string("hmm"))
  let empty_text = #("text", json.string(""))
  let signature = #("signature", json.string("signed"))
  let redacted = #("redactedContent", json.string("AQI="))
  list.each(
    [#(text, redacted), #(signature, redacted), #(empty_text, redacted)],
    fn(pair) {
      list.each(
        [
          [reasoning_delta([pair.0, pair.1])],
          [reasoning_delta([pair.0]), reasoning_delta([pair.1])],
          [reasoning_delta([pair.1]), reasoning_delta([pair.0])],
        ],
        fn(deltas) {
          let assert Error(types.InvalidEvent(_)) =
            run_native(reasoning_events(deltas))
        },
      )
    },
  )
  // Text then signature is valid, but the delta itself is still a union.
  let assert Error(types.InvalidEvent(_)) =
    run_native(
      reasoning_events([
        reasoning_delta([text, signature]),
      ]),
    )
  let assert Error(types.InvalidEvent(_)) =
    converse_stream.decode_response(native_response(
      [
        json.object([
          #(
            "reasoningContent",
            json.object([
              #("reasoningText", json.object([text, signature])),
              redacted,
            ]),
          ),
        ]),
        json.object([#("text", json.string("answer"))]),
      ],
      "end_turn",
    ))
  Nil
}

pub fn reserved_reasoning_text_delta_cannot_override_known_reasoning_test() -> Nil {
  let reserved = #(
    "reasoningText",
    json.object([
      #("text", json.string("opaque")),
      #("signature", json.string("opaque-signature")),
      #("future", json.string("keep")),
    ]),
  )
  let assert Error(types.Unsupported(_)) =
    run_native(
      reasoning_events([
        reasoning_delta([reserved]),
      ]),
    )
  list.each(
    [
      #("text", json.string("hmm")),
      #("signature", json.string("signed")),
      #("redactedContent", json.string("AQI=")),
    ],
    fn(known) {
      list.each(
        [
          [reasoning_delta([reserved, known])],
          [reasoning_delta([reserved]), reasoning_delta([known])],
          [reasoning_delta([known]), reasoning_delta([reserved])],
        ],
        fn(deltas) {
          let assert Error(types.Unsupported(_)) =
            run_native(reasoning_events(deltas))
        },
      )
    },
  )
  Nil
}

fn assert_exact_native_replay(
  turn: types.Turn,
  expected: List(json.Json),
) -> Nil {
  let assert [item] = turn.output
  let assert Ok(restored) =
    json.parse(
      json.to_string(types.replay_json(item)),
      types.replay_decoder(types.ChatCompletions),
    )
  let request =
    types.Request(
      "deepseek.r1-v1:0",
      None,
      [types.User("go"), types.Replay(restored)],
      [],
      Some(100),
      types.defaults,
    )
  let assert Ok(tree) = converse_wire.encode_body(request)
  let assert Ok(messages) =
    json.parse(
      string_tree.to_string(tree),
      decode.field("messages", decode.list(decode.dynamic), decode.success),
    )
  let assert [_, assistant] = messages
  let assert Ok(replayed) =
    decode.run(
      assistant,
      decode.field("content", decode.list(decode.dynamic), decode.success),
    )
  // Compare decoded JSON values: object ordering is not part of the contract.
  let assert Ok(expected) =
    json.parse(
      json.to_string(json.preprocessed_array(expected)),
      decode.list(decode.dynamic),
    )
  assert replayed == expected
  Nil
}

pub fn synchronous_unsigned_signed_and_redacted_reasoning_replay_unchanged_test() -> Nil {
  list.each(
    [
      [#("reasoningText", json.object([#("text", json.string("hmm"))]))],
      [
        #(
          "reasoningText",
          json.object([
            #("text", json.string("hmm")),
            #("signature", json.string("sig/no-rewrite")),
            #("future", json.object([#("v", json.int(3))])),
          ]),
        ),
        #("vendor", json.object([#("v", json.int(4))])),
      ],
      [
        #("redactedContent", json.string("AQI=")),
        #("vendor", json.string("keep")),
      ],
    ],
    fn(fields) {
      let blocks = [
        json.object([#("reasoningContent", json.object(fields))]),
        json.object([#("text", json.string("answer"))]),
      ]
      let assert Ok(turn) =
        converse_stream.decode_response_for_model(
          "deepseek.r1-v1:0",
          native_response(blocks, "end_turn"),
        )
      assert turn.tool_calls == []
      assert_exact_native_replay(turn, blocks)
    },
  )
  Nil
}

pub fn invalid_redacted_bytes_are_rejected_in_sync_and_stream_test() -> Nil {
  list.each([json.string("not-base64!"), json.null(), json.int(3)], fn(bytes) {
    let assert Error(types.InvalidEvent(_)) =
      converse_stream.decode_response(native_response(
        [
          json.object([
            #(
              "reasoningContent",
              json.object([
                #("redactedContent", bytes),
              ]),
            ),
          ]),
        ],
        "end_turn",
      ))
    let assert Error(types.InvalidEvent(_)) =
      run_native(
        reasoning_events([
          reasoning_delta([#("redactedContent", bytes)]),
        ]),
      )
  })
  Nil
}

pub fn present_invalid_reasoning_signatures_do_not_become_absent_test() -> Nil {
  list.each([json.null(), json.int(3), json.object([])], fn(signature) {
    let assert Error(types.InvalidEvent(_)) =
      converse_stream.decode_response(native_response(
        [
          json.object([
            #(
              "reasoningContent",
              json.object([
                #(
                  "reasoningText",
                  json.object([
                    #("text", json.string("hmm")),
                    #("signature", signature),
                  ]),
                ),
              ]),
            ),
          ]),
        ],
        "end_turn",
      ))
    let assert Error(types.InvalidEvent(_)) =
      run_native(
        reasoning_events([
          reasoning_delta([#("text", json.string("hmm"))]),
          reasoning_delta([#("signature", signature)]),
        ]),
      )
  })
  Nil
}

pub fn native_client_tool_and_non_conflicting_opaque_reasoning_stay_intact_test() -> Nil {
  let tool =
    json.object([
      #(
        "toolUse",
        json.object([
          #("toolUseId", json.string("id")),
          #("name", json.string("python")),
          #("input", json.object([#("code", json.string("right"))])),
          #("future", json.object([#("binding", json.string("keep"))])),
        ]),
      ),
    ])
  let assert Ok(turn) =
    converse_stream.decode_response_for_model(
      "deepseek.r1-v1:0",
      native_response([tool], "tool_use"),
    )
  let assert [types.ToolCall("id", "python", arguments)] = turn.tool_calls
  let assert Ok(code) =
    json.parse(arguments, decode.field("code", decode.string, decode.success))
  assert code == "right"
  assert_exact_native_replay(turn, [tool])
  let vendor = #("vendor", json.object([#("v", json.int(3))]))
  let assert Ok(turn) =
    run_native(
      reasoning_events([
        reasoning_delta([#("text", json.string("hmm")), vendor]),
        reasoning_delta([vendor]),
      ]),
    )
  assert_exact_native_replay(turn, [
    json.object([
      #(
        "reasoningContent",
        json.object([
          #("reasoningText", json.object([#("text", json.string("hmm"))])),
          vendor,
        ]),
      ),
    ]),
  ])
  Nil
}

/// Rejected types expose fixed labels only; unknown values remain redacted.
pub fn tool_type_diagnostic_is_allowlisted_and_still_refuses_test() -> Nil {
  list.each(
    [
      #(json.string("server_tool_use"), "server_tool_use"),
      #(json.string("SECRET_RESPONSE_SENTINEL"), "unknown string (redacted)"),
      #(json.string(""), "unknown string (redacted)"),
      #(json.null(), "malformed value (redacted)"),
      #(json.int(3), "malformed value (redacted)"),
      #(
        json.object([#("secret", json.string("SECRET_RESPONSE_SENTINEL"))]),
        "malformed value (redacted)",
      ),
    ],
    fn(pair) {
      let #(value, detail) = pair
      let fields = [
        #("toolUseId", json.string("fixture-id")),
        #("name", json.string("fixture-python")),
        #("type", value),
      ]
      let expected =
        Error(types.Unsupported(
          "Converse toolUse.type is not supported: " <> detail,
        ))
      assert converse_stream.decode_response(native_response(
          [
            json.object([
              #(
                "toolUse",
                json.object([
                  #(
                    "input",
                    json.object([
                      #("code", json.string("SECRET_ARGUMENT_SENTINEL")),
                    ]),
                  ),
                  ..fields
                ]),
              ),
            ]),
          ],
          "tool_use",
        ))
        == expected
      assert run_native([
          "{\"messageStart\":{\"role\":\"assistant\"}}",
          tool_start(fields),
        ])
        == expected
    },
  )
}

/// Claude's explicit client marker must decode exactly like absent type,
/// while retaining the original type and opaque metadata in same-model replay.
pub fn typed_client_tool_stream_sync_and_replay_test() -> Nil {
  let tool =
    json.object([
      #("toolUseId", json.string("fixture-id")),
      #("name", json.string("python")),
      #("type", json.string("tool_use")),
      #("input", json.object([#("code", json.string("print(1)"))])),
      #("future", json.object([#("binding", json.string("keep"))])),
    ])
  let block = json.object([#("toolUse", tool)])
  let assert Ok(whole) =
    converse_stream.decode_response_for_model(
      "deepseek.r1-v1:0",
      native_response([block], "tool_use"),
    )
  let assert Ok(streamed) =
    run_native([
      "{\"messageStart\":{\"role\":\"assistant\"}}",
      tool_start([
        #("toolUseId", json.string("fixture-id")),
        #("name", json.string("python")),
        #("type", json.string("tool_use")),
        #("future", json.object([#("binding", json.string("keep"))])),
      ]),
      "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"toolUse\":{\"input\":\"{\\\"code\\\":\"}}}}",
      "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"toolUse\":{\"input\":\"\\\"print(1)\\\"}\"}}}}",
      "{\"contentBlockStop\":{\"contentBlockIndex\":0}}",
      "{\"messageStop\":{\"stopReason\":\"tool_use\"}}",
      "{\"metadata\":{\"usage\":{\"inputTokens\":1,\"outputTokens\":2,\"totalTokens\":3}}}",
    ])
  list.each([whole, streamed], fn(turn) {
    assert turn.tool_calls
      == [types.ToolCall("fixture-id", "python", "{\"code\":\"print(1)\"}")]
    assert_exact_native_replay(turn, [block])
    let assert [item] = turn.output
    let assert Ok(restored) =
      json.parse(
        json.to_string(types.replay_json(item)),
        types.replay_decoder(types.ChatCompletions),
      )
    let request =
      types.Request(
        "deepseek.r1-v1:0",
        None,
        [
          types.User("go"),
          types.Replay(restored),
          types.ToolOutput("fixture-id", "1", []),
        ],
        [],
        Some(100),
        types.defaults,
      )
    let assert Ok(encoded) = converse_wire.encode_body(request)
    let assert Ok(messages) =
      json.parse(
        string_tree.to_string(encoded),
        decode.field("messages", decode.list(decode.dynamic), decode.success),
      )
    assert list.length(messages) == 3
    let assert [_, _, result_message] = messages
    let assert Ok(result_id) =
      decode.run(
        result_message,
        decode.subfield(
          ["content"],
          decode.list(decode.subfield(
            ["toolResult", "toolUseId"],
            decode.string,
            decode.success,
          )),
          decode.success,
        ),
      )
    assert result_id == ["fixture-id"]
    let changed_model = types.Request(..request, model: "other-model")
    let assert Error(types.InvalidRequest(_)) =
      converse_wire.encode_body(changed_model)
  })
}

/// The client marker does not relax end-of-stream or argument validation.
pub fn typed_client_tool_requires_complete_stream_and_object_arguments_test() -> Nil {
  let start =
    tool_start([
      #("toolUseId", json.string("fixture-id")),
      #("name", json.string("python")),
      #("type", json.string("tool_use")),
    ])
  let assert Error(types.UnexpectedEnd) =
    run_native([
      "{\"messageStart\":{\"role\":\"assistant\"}}", start,
      "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"toolUse\":{\"input\":\"{}\"}}}}",
      "{\"contentBlockStop\":{\"contentBlockIndex\":0}}",
      "{\"messageStop\":{\"stopReason\":\"tool_use\"}}",
    ])
  let assert Error(types.InvalidEvent(_)) =
    run_native([
      "{\"messageStart\":{\"role\":\"assistant\"}}", start,
      "{\"contentBlockDelta\":{\"contentBlockIndex\":0,\"delta\":{\"toolUse\":{\"input\":\"[]\"}}}}",
      "{\"contentBlockStop\":{\"contentBlockIndex\":0}}",
      "{\"messageStop\":{\"stopReason\":\"tool_use\"}}",
      "{\"metadata\":{\"usage\":{\"inputTokens\":1,\"outputTokens\":2,\"totalTokens\":3}}}",
    ])
  Nil
}
