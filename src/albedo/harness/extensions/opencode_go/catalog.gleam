//// OpenCode Go catalog: model context limits, modalities, reasoning effort,
//// and live /models entitlement discovery.

import albedo/harness/extension
import albedo/harness/extensions/models/extension as models
import albedo/harness/model_lists
import albedo/harness/settings
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub const default_base_url = "https://opencode.ai/inference/go/v1"

pub fn catalog() -> extension.ModelCatalog {
  extension.ModelCatalog(lookup, list_models, None)
}

fn lookup(id: String, at: Option(String)) -> Option(extension.ModelInfo) {
  let is_opencode_go_endpoint = case at {
    None -> True
    Some(url) -> is_endpoint(url)
  }
  use <- bool.guard(!is_opencode_go_endpoint, None)

  let target_endpoint = option.unwrap(at, default_base_url)
  let listed = model_lists.saved("opencode-go", list_key(at))
  let base =
    extension.ModelInfo(
      ..extension.blank_model(id, "opencode-go"),
      endpoint: Some(target_endpoint),
      environment: ["OPENCODE_GO_API_KEY", "OPENCODE_API_KEY"],
      source: "OpenCode Go catalog",
    )
  case models.lookup_provider("opencode-go", id) {
    Some(found) -> {
      use <- bool.guard(
        at == None
          && models.lookup_provider("anthropic", id) != None
          && result.is_error(listed),
        None,
      )
      Some(
        extension.ModelInfo(
          ..found,
          provider: "opencode-go",
          endpoint: Some(target_endpoint),
          environment: ["OPENCODE_GO_API_KEY", "OPENCODE_API_KEY"],
        ),
      )
    }
    None -> {
      use <- bool.guard(!list.contains(result.unwrap(listed, []), id), None)
      Some(models.complete_model(base, Some(target_endpoint)))
    }
  }
}

fn is_endpoint(url: String) -> Bool {
  let trimmed = string.remove_suffix(string.lowercase(url), "/")
  trimmed == default_base_url
  || trimmed == "https://opencode.ai/zen/go/v1"
  || string.contains(trimmed, "opencode.ai/inference/go")
  || string.contains(trimmed, "opencode.ai/zen/go")
  || string.contains(trimmed, "opencode-go")
}

fn list_models(
  provider: String,
  endpoint: Option(String),
) -> extension.Listing {
  case provider {
    "opencode-go" -> {
      let home = settings.home()
      extension.Remote(
        list_key(endpoint),
        fn() { models(home, option.unwrap(endpoint, "")) },
        models.list("opencode-go", None),
      )
    }
    _ -> extension.Unlisted
  }
}

/// Lists are kept per endpoint; no endpoint means the default one.
fn list_key(endpoint: Option(String)) -> String {
  string.remove_suffix(option.unwrap(endpoint, default_base_url), "/")
}

@external(erlang, "albedo_opencode_go", "models")
fn fetch_models(
  home: String,
  endpoint: String,
) -> Result(#(Int, BitArray), String)

fn models(home: String, endpoint: String) -> Result(List(String), String) {
  use #(status, body) <- result.try(fetch_models(home, endpoint))
  case status {
    200 -> model_ids(body)
    _ -> Error("endpoint returned HTTP " <> int.to_string(status))
  }
}

/// A body without a `data` list is refused; rows without a string id are
/// skipped.
fn model_ids(body: BitArray) -> Result(List(String), String) {
  case json.parse_bits(body, decode.at(["data"], decode.list(decode.dynamic))) {
    Ok(rows) -> Ok(listed_ids(rows))
    Error(json.UnableToDecode(_)) -> Error("unexpected /models response shape")
    Error(_) -> Error("invalid JSON from /models")
  }
}

fn listed_ids(rows: List(Dynamic)) -> List(String) {
  rows
  |> list.filter_map(fn(row) {
    decode.run(row, decode.at(["id"], decode.string))
  })
  |> list.filter(is_chat_model)
  |> list.sort(string.compare)
  |> list.unique
}

// Exclude image generation, TTS, audio, realtime, and speech routes.
fn is_chat_model(id: String) -> Bool {
  id != "auto"
  && !list.any(["audio", "tts", "realtime", "image", "asr"], fn(marker) {
    string.contains(id, marker)
  })
}
