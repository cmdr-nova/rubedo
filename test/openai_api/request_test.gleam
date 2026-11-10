//// Replay must retain foreign fields and reject protocol or image mismatches.
//// Direct inputs cover invalid metadata that daemon admission rejects first.

import albedo/harness/extensions/codex/wire as codex_wire
import albedo/harness/extensions/mistral/wire as mistral_wire
import albedo/harness/extensions/opencode_go/wire as go_wire

import albedo/openai_api as openai
import albedo/openai_api/request
import albedo/openai_api/types
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/string_tree

fn body(protocol: types.Protocol, request: types.Request) -> String {
  let assert Ok(body) = request.encode(protocol, request)
  string_tree.to_string(body)
}

/// Codex caches by prefix in the order instructions, tools, input: only the
/// start every session shares stays in its instructions, and the workspace's
/// context opens the input as a developer message, so sessions share
/// instructions and tools. Other Responses servers get the instructions whole.
pub fn codex_moves_workspace_context_after_the_tools_test() -> Nil {
  let request =
    types.Request(
      ..openai.request("model", [types.User("hi")]),
      instructions: Some(
        "base prompt é\n\n<extension-context>x</extension-context>",
      ),
      options: types.Options(..types.defaults, shared_instructions: 14),
    )
  let shape = {
    use instructions <- decode.field("instructions", decode.string)
    use input <- decode.field(
      "input",
      decode.list({
        use role <- decode.field("role", decode.string)
        use content <- decode.field("content", decode.string)
        decode.success(#(role, content))
      }),
    )
    decode.success(#(instructions, input))
  }
  let assert Ok(encoded) =
    codex_wire.encode("session", types.Responses, request)
  let assert Ok(#(
    "base prompt é",
    [
      #("developer", "<extension-context>x</extension-context>"),
      #("user", "hi"),
    ],
  )) = json.parse(string_tree.to_string(encoded), shape)
  let assert Ok(#(whole, [#("user", "hi")])) =
    json.parse(body(types.Responses, request), shape)
  assert whole == "base prompt é\n\n<extension-context>x</extension-context>"
  // Chat Completions keeps the whole system prompt in its first message.
  let assert Ok([first, ..]) =
    json.parse(
      body(types.ChatCompletions, request),
      decode.field(
        "messages",
        decode.list(decode.field("content", decode.string, decode.success)),
        decode.success,
      ),
    )
  assert first == "base prompt é\n\n<extension-context>x</extension-context>"
}

pub fn service_tier_is_encoded_only_when_explicit_for_supported_policies_test() -> Nil {
  let ordinary = openai.request("model", [])
  let assert Ok(Nil) =
    json.parse(body(types.Responses, ordinary), {
      use _ <- decode.field("model", decode.string)
      decode.success(Nil)
    })
  let fast =
    types.Request(
      ..ordinary,
      options: types.Options(..types.defaults, service_tier: Some("priority")),
    )
  let assert Ok("priority") =
    json.parse(body(types.Responses, fast), {
      use tier <- decode.field("service_tier", decode.string)
      decode.success(tier)
    })
  let codex_client =
    codex_wire.client(
      "https://chatgpt.com/backend-api",
      "token",
      "account",
      "session",
    )
  let assert True =
    list.contains(
      codex_wire.headers(codex_client, fast.model, fast.options.service_tier),
      #("x-codex-routing-hint", "model=model;tier=priority"),
    )
  let assert True =
    list.contains(
      codex_wire.headers(
        codex_client,
        ordinary.model,
        ordinary.options.service_tier,
      ),
      #("x-codex-routing-hint", "model=model"),
    )
  let assert Ok("priority") =
    json.parse(
      string_tree.to_string(result.unwrap(
        codex_wire.encode("session", types.Responses, fast),
        string_tree.from_string(""),
      )),
      {
        use tier <- decode.field("service_tier", decode.string)
        decode.success(tier)
      },
    )
  list.each(
    [
      go_wire.encode_openai,
      fn(protocol, request) {
        mistral_wire.encode("session", protocol, request)
      },
    ],
    fn(encode) {
      let assert Ok(None) =
        json.parse(
          string_tree.to_string(result.unwrap(
            encode(types.ChatCompletions, fast),
            string_tree.from_string(""),
          )),
          {
            use _ <- decode.field("model", decode.string)
            use service_tier <- decode.optional_field(
              "service_tier",
              None,
              decode.optional(decode.string),
            )
            decode.success(service_tier)
          },
        )
      Nil
    },
  )
  Nil
}

pub fn codex_blue_wire_is_explicit_and_independent_of_fast_test() -> Nil {
  let ordinary = openai.request("canonical-model", [])
  let encoded = fn(request) {
    string_tree.to_string(result.unwrap(
      codex_wire.encode("session", types.Responses, request),
      string_tree.from_string(""),
    ))
  }
  let assert Ok(None) =
    json.parse(encoded(ordinary), {
      use _ <- decode.field("model", decode.string)
      use programs <- decode.optional_field(
        "access_programs",
        None,
        decode.optional(decode.dynamic),
      )
      decode.success(programs)
    })
  let blue =
    types.Request(
      ..ordinary,
      options: types.Options(
        ..types.defaults,
        cyber_access: Some("daybreak_blue"),
        service_tier: Some("priority"),
      ),
    )
  let assert Ok(#("canonical-model", "daybreak_blue", "priority")) =
    json.parse(encoded(blue), {
      use model <- decode.field("model", decode.string)
      use cyber <- decode.then(decode.at(
        ["access_programs", "cyber"],
        decode.string,
      ))
      use tier <- decode.field("service_tier", decode.string)
      decode.success(#(model, cyber, tier))
    })
  Nil
}

pub fn replay_preserves_unknown_fields_and_refuses_other_protocol_test() -> Result(
  string_tree.StringTree,
  types.Error,
) {
  let assert Ok(item) =
    json.parse(
      "{\"type\":\"reasoning\",\"encrypted_content\":\"opaque\",\"future\":{\"x\":1}}",
      types.replay_decoder(types.Responses),
    )
  let request = openai.request("model", [types.Replay(item)])
  let encoded = body(types.Responses, request)
  assert json.parse(
      encoded,
      decode.at(["input"], decode.list(decode.at(["future", "x"], decode.int))),
    )
    == Ok([1])
  let assert Error(types.InvalidRequest(_)) =
    request.encode(types.ChatCompletions, request)
}

pub fn validates_image_metadata_bounds_test() -> Result(
  types.Image,
  types.Error,
) {
  let assert Error(types.InvalidRequest(_)) =
    types.image("image/gif", "aGVsbG8=", 2, 3, 5)
  let assert Error(types.InvalidRequest(_)) =
    types.image("image/png", "aGVsbG8=", 10_000, 5000, 5)
  let assert Error(types.InvalidRequest(_)) =
    types.image("image/png", "aGVsbG8=", 2, 3, types.max_image_bytes + 1)
}

// Persisting a valid image must not reinterpret its padded base64 length as
// the decoded file length. Stored payloads remain lazy during validation.
pub fn inline_and_stored_images_have_the_same_size_contract_test() -> Nil {
  list.each(
    [
      types.max_image_bytes - 1,
      types.max_image_bytes,
      types.max_image_bytes + 1,
    ],
    fn(bytes) {
      let encoded_size = 4 * { { bytes + 2 } / 3 }
      let data = string.repeat("A", encoded_size)
      let inline = types.image("image/png", data, 2, 3, bytes)
      let stored =
        types.stored_image(
          "image/png",
          "hash",
          encoded_size,
          fn() { panic as "metadata validation read a stored payload" },
          2,
          3,
          bytes,
        )
      assert result.map(inline, types.image_meta)
        == result.map(stored, types.image_meta)
      assert result.is_ok(inline) == { bytes <= types.max_image_bytes }
    },
  )
}
