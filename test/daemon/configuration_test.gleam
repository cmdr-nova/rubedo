//// Bedrock API selection is extension-owned. Replay keeps chat_completions;
//// saved profiles preserve omitted Messages mode and explicit API selection.

import albedo/harness/sdk/profiles as configuration
import albedo/harness/sdk/settings_store
import albedo/harness/settings/projection
import albedo/openai_api/types
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleeunit/should

fn null() -> Dynamic {
  settings_store.null()
}

fn profile(api: List(#(String, Dynamic))) -> Dynamic {
  dynamic.properties([
    #(dynamic.string("extension"), dynamic.string("bedrock")),
    #(dynamic.string("model"), dynamic.string(" amazon.nova-pro-v1:0 ")),
    #(dynamic.string("protocol"), dynamic.string("chat_completions")),
    ..list.map(api, fn(field) { #(dynamic.string(field.0), field.1) })
  ])
}

pub fn bedrock_default_api_stays_omitted_test() -> Nil {
  let assert Ok(saved) = configuration.validate_profile("bedrock", profile([]))
  saved.api |> should.equal(None)
  saved.protocol |> should.equal(types.ChatCompletions)
  let assert Ok(normalized) =
    configuration.normalize_profile("bedrock", profile([]))
  dict.has_key(normalized, "api") |> should.be_false
  let assert Ok(model) = dict.get(normalized, "model")
  decode.run(model, decode.string) |> should.equal(Ok("amazon.nova-pro-v1:0"))
}

pub fn bedrock_explicit_apis_survive_normalization_test() -> Nil {
  check_mode("messages")
  check_mode("converse")
}

fn check_mode(api: String) -> Nil {
  let raw =
    profile([
      #("api", dynamic.string(api)),
      #(
        "accountIds",
        dynamic.list([dynamic.string("first"), dynamic.string("second")]),
      ),
    ])
  let assert Ok(saved) = configuration.validate_profile("bedrock", raw)
  saved.api |> should.equal(Some(api))
  saved.account_id |> should.equal(None)
  saved.account_ids |> should.equal(Some(["first", "second"]))
  saved.protocol |> should.equal(types.ChatCompletions)
  let assert Ok(normalized) = configuration.normalize_profile("bedrock", raw)
  let assert Ok(value) = dict.get(normalized, "api")
  decode.run(value, decode.string) |> should.equal(Ok(api))
  let assert Ok(ids) = dict.get(normalized, "accountIds")
  decode.run(ids, decode.list(decode.string))
  |> should.equal(Ok(["first", "second"]))
  let assert Ok(protocol) = dict.get(normalized, "protocol")
  decode.run(protocol, decode.string) |> should.equal(Ok("chat_completions"))
}

pub fn unknown_bedrock_apis_are_invalid_test() -> Nil {
  reject_mode(dynamic.string(""))
  reject_mode(dynamic.string("converse_stream"))
  reject_mode(dynamic.string("Converse"))
  reject_mode(dynamic.string(" converse"))
  reject_mode(dynamic.string("converse "))
  reject_mode(dynamic.string("responses"))
  reject_mode(dynamic.int(1))
  reject_mode(dynamic.bool(True))
  reject_mode(null())
}

fn reject_mode(api: Dynamic) -> Nil {
  let raw = profile([#("api", api)])
  configuration.validate_profile("bedrock", raw)
  |> result.is_error
  |> should.be_true
  configuration.normalize_profile("bedrock", raw)
  |> result.is_error
  |> should.be_true
}

pub fn saved_config_validation_rejects_unknown_bedrock_api_test() -> Nil {
  let named =
    dynamic.properties([
      #(dynamic.string("active"), dynamic.string("bedrock")),
      #(
        dynamic.string("providers"),
        dynamic.properties([
          #(
            dynamic.string("bedrock"),
            profile([#("api", dynamic.string("unknown"))]),
          ),
        ]),
      ),
    ])
  configuration.validate_saved_config(named)
  |> result.is_error
  |> should.be_true
}

pub fn bedrock_api_survives_http_projection_test() -> Nil {
  let saved = profile([#("api", dynamic.string("converse"))])
  let config =
    dynamic.properties([
      #(dynamic.string("active"), dynamic.string("bedrock")),
      #(
        dynamic.string("providers"),
        dynamic.properties([
          #(dynamic.string("bedrock"), saved),
        ]),
      ),
    ])
  let empty = dynamic.properties([])
  let documents =
    dict.from_list([
      #("config.json", config),
      #("creds.json", empty),
      #("extensions.json", empty),
      #("capabilities.json", empty),
      #("picker.json", empty),
    ])
  let assert Ok(projected) = projection.groups(documents, [])
  decode.run(
    projected,
    decode.at(["providers", "profiles", "bedrock", "api"], decode.string),
  )
  |> should.equal(Ok("converse"))
  decode.run(
    projected,
    decode.at(["providers", "profiles", "bedrock", "protocol"], decode.string),
  )
  |> should.equal(Ok("chat_completions"))
}

@external(erlang, "albedo_configuration_test_support", "http_roundtrip")
fn http_roundtrip() -> Nil

@external(erlang, "albedo_configuration_test_support", "named_profile_isolation")
fn named_profile_isolation() -> Nil

pub fn http_profile_patch_roundtrip_and_cas_test() -> Nil {
  http_roundtrip()
}

pub fn invalid_bedrock_api_only_disables_its_profile_test() -> Nil {
  named_profile_isolation()
}
