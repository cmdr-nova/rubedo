//// OpenCode Zen catalog: live `/models` discovery, so the free tier's
//// `-free` ids the gateway adds and retires appear without an albedo
//// release, with models.dev's `opencode` namespace filling in the context
//// limits, modalities, and reasoning tiers a bare id cannot carry.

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

/// The gateway root. It serves both the catalog and inference, and is the
/// endpoint OpenCode's own free-tier requests go to.
pub const default_base_url = "https://opencode.ai/zen/v1"

pub fn catalog() -> extension.ModelCatalog {
  extension.ModelCatalog(lookup, list_models, None)
}

fn lookup(id: String, at: Option(String)) -> Option(extension.ModelInfo) {
  use <- bool.guard(!is_endpoint(at), None)

  let target_endpoint = option.unwrap(at, default_base_url)
  case models.lookup_provider("opencode", id) {
    Some(found) ->
      Some(
        extension.ModelInfo(
          ..found,
          model: id,
          provider: "opencode-zen",
          endpoint: Some(target_endpoint),
          environment: ["OPENCODE_ZEN_API_KEY", "OPENCODE_API_KEY"],
          source: "OpenCode Zen catalog, limits from " <> found.source,
        ),
      )
    None -> {
      // Not a model models.dev knows: answer only for one the gateway
      // actually lists, rather than inventing an entry for any id.
      let listed =
        model_lists.saved("opencode-zen", list_key(at)) |> result.unwrap([])
      use <- bool.guard(!list.contains(listed, id), None)
      Some(models.complete_model(
        extension.ModelInfo(
          ..extension.blank_model(id, "opencode-zen"),
          endpoint: Some(target_endpoint),
          environment: ["OPENCODE_ZEN_API_KEY", "OPENCODE_API_KEY"],
          source: "OpenCode Zen catalog",
        ),
        Some(target_endpoint),
      ))
    }
  }
}

/// Whether `at` names the OpenCode gateway, so this catalog answers only for
/// an OpenCode endpoint and not for the same model id elsewhere.
fn is_endpoint(at: Option(String)) -> Bool {
  case at {
    None -> True
    Some(url) -> {
      let trimmed = string.remove_suffix(string.lowercase(url), "/")
      string.contains(trimmed, "opencode.ai/zen")
      || string.contains(trimmed, "opencode.ai/inference/openai")
      || string.contains(trimmed, "opencode-zen")
    }
  }
}

fn list_models(
  provider: String,
  endpoint: Option(String),
) -> extension.Listing {
  case provider {
    "opencode-zen" -> {
      let home = settings.home()
      let url = option.unwrap(endpoint, default_base_url)
      extension.Remote(list_key(endpoint), fn() { models(home, url) }, [])
    }
    _ -> extension.Unlisted
  }
}

/// Lists are kept per endpoint; no endpoint means the default one.
fn list_key(endpoint: Option(String)) -> String {
  string.remove_suffix(option.unwrap(endpoint, default_base_url), "/")
}

@external(erlang, "albedo_opencode_zen", "models")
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

// Exclude non-chat routes and the gateway's placeholder entries.
fn is_chat_model(id: String) -> Bool {
  id != "auto"
  && id != "test"
  && !list.any(["audio", "tts", "realtime", "image", "asr"], fn(marker) {
    string.contains(id, marker)
  })
}
