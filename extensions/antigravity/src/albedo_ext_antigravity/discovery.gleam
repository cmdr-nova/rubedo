//// Model discovery. Model ids and their model_enum labels change server
//// side, so the cached catalog is whatever fetchAvailableModels last
//// reported, refreshed in the background once it is six hours old.

import albedo_ext_antigravity/accounts
import albedo_ext_antigravity/identity
import albedo_file
import albedo_http/buffered
import albedo_process/once
import albedo_protect
import albedo_sdk/credential_store
import albedo_sdk/http
import albedo_sdk/network
import albedo_sdk/network_context
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/regexp
import gleam/result
import gleam/string

const catalog_max_age_ms = 21_600_000

const endpoint = "https://daily-cloudcode-pa.googleapis.com"

const manifest_url =
  "https://antigravity-hub-auto-updater-974169037036.us-central1.run.app/manifest/latest-arm64-mac.yml"

/// Starts a background reload when the cached catalog is missing or stale.
/// One reload runs at a time; a refresh while one runs does nothing.
pub fn refresh(home: String) -> Nil {
  case stale(home, catalog_max_age_ms) {
    False -> Nil
    True -> {
      let _ =
        once.start(
          once.new("albedo_ext_antigravity/discovery"),
          "refresh",
          fn() {
            let _ = reload(home)
            Nil
          },
        )
      Nil
    }
  }
}

/// Fetches the offered models with the first usable account and replaces
/// the cached catalog.
pub fn reload(home: String) -> Result(Nil, String) {
  use <- network_context.routed(network.Extension("antigravity"))
  case albedo_protect.attempt(fn() { fetch(home) }) {
    Ok(result) -> result
    Error(_) -> Error("Antigravity model discovery failed")
  }
}

fn fetch(home: String) -> Result(Nil, String) {
  use account <- result.try(accounts.discovery(home))
  let version = manifest_version()
  use text <- result.try(fetch_models(account.tokens.access, version))
  store(home, identity.catalog_name, text)
}

/// The latest client version the auto-updater announces, or the default.
fn manifest_version() -> String {
  let headers = [
    #("user-agent", "electron-builder"),
    #("cache-control", "no-cache"),
  ]
  let version = {
    use #(status, body) <- result.try(
      http.get(manifest_url, headers, buffered.Timeouts(5000, 5000))
      |> result.replace_error(Nil),
    )
    use <- guard(status == 200)
    use body <- result.try(bit_array.to_string(body))
    use re <- result.try(
      regexp.compile(
        "^\\s*version\\s*:\\s*['\"]?(\\d+\\.\\d+\\.\\d+)",
        regexp.Options(case_insensitive: False, multi_line: True),
      )
      |> result.replace_error(Nil),
    )
    case regexp.scan(re, body) {
      [regexp.Match(submatches: [Some(version), ..], ..), ..] -> Ok(version)
      _ -> Error(Nil)
    }
  }
  result.unwrap(version, identity.default_version)
}

fn guard(condition: Bool, next: fn() -> Result(a, Nil)) -> Result(a, Nil) {
  case condition {
    True -> next()
    False -> Error(Nil)
  }
}

fn fetch_models(token: String, version: String) -> Result(String, String) {
  let headers = [
    #("authorization", "Bearer " <> token),
    #("user-agent", identity.user_agent_for(version)),
  ]
  case
    http.post_json(
      endpoint <> "/v1internal:fetchAvailableModels",
      headers,
      json.object([]),
      buffered.Timeouts(15_000, 10_000),
    )
  {
    Ok(#(200, body)) ->
      case json.parse_bits(body, decode.dynamic) {
        // An undecodable body failed the whole discovery before.
        Error(_) -> Error("Antigravity model discovery failed")
        Ok(response) -> catalog_text(response, version)
      }
    Ok(#(status, _)) ->
      Error(
        "Antigravity model discovery failed (" <> int.to_string(status) <> ")",
      )
    Error(_) -> Error("Antigravity model discovery failed")
  }
}

/// The cached catalog for a fetchAvailableModels response.
fn catalog_text(response: Dynamic, version: String) -> Result(String, String) {
  case decode.run(response, decode.at(["models"], fields())) {
    Error(_) -> Error("Antigravity model discovery response is invalid")
    Ok(models) -> {
      let #(models, renamed) = offered_models(response, models)
      // Keys in the order the earlier Erlang map encoding wrote them.
      json.object([
        #("models", json.preprocessed_array(models)),
        #(
          "renamed",
          renamed
            |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
            |> list.map(fn(pair) { #(pair.0, json.string(pair.1)) })
            |> json.object,
        ),
        #("version", json.string(version)),
      ])
      |> json.to_string
      |> Ok
    }
  }
}

fn offered_models(
  response: Dynamic,
  models: Dict(String, Dynamic),
) -> #(List(Json), List(#(String, String))) {
  let renamed =
    decode.run(response, decode.at(["deprecatedModelIds"], fields()))
    |> result.unwrap(dict.new())
    |> dict.to_list
    |> list.filter_map(fn(pair) {
      case decode.run(pair.1, decode.at(["newModelId"], decode.string)) {
        Ok("") | Error(_) -> Error(Nil)
        Ok(new) -> Ok(#(pair.0, new))
      }
    })
  let live = dict.drop(models, list.map(renamed, fn(pair) { pair.0 }))
  let order = case recommended(response) {
    [] -> live |> dict.keys |> list.sort(string.compare) |> list.map(Some)
    ids -> ids
  }
  let offered =
    list.filter_map(order, fn(id) {
      case id {
        Some(id) ->
          case dict.get(live, id) {
            Ok(model) -> offered(id, model) |> option.to_result(Nil)
            Error(Nil) -> Error(Nil)
          }
        None -> Error(Nil)
      }
    })
  #(offered, renamed)
}

/// A JSON object's fields. Any other value fails.
fn fields() -> decode.Decoder(Dict(String, Dynamic)) {
  decode.dict(decode.string, decode.dynamic)
}

/// The ids the real client's agent picker shows, in its order. An id that is
/// not a string stays in place as `None` and names no model.
fn recommended(response: Dynamic) -> List(Option(String)) {
  let groups = {
    use sorts <- decode.field("agentModelSorts", decode.list(decode.dynamic))
    case sorts {
      [first, ..] ->
        case
          decode.run(first, decode.at(["groups"], decode.list(decode.dynamic)))
        {
          Ok(groups) -> decode.success(groups)
          Error(_) -> decode.success([])
        }
      [] -> decode.success([])
    }
  }
  case decode.run(response, groups) {
    Error(_) -> []
    Ok(groups) ->
      list.flat_map(groups, fn(group) {
        case
          decode.run(
            group,
            decode.at(
              ["modelIds"],
              decode.list(
                decode.one_of(decode.string |> decode.map(Some), [
                  decode.success(None),
                ]),
              ),
            ),
          )
        {
          Ok(ids) -> ids
          Error(_) -> []
        }
      })
  }
}

/// The catalog entry for a chat model. Internal, disabled, autocomplete
/// (`tab_*`), and unnamed tier aliases are not agent models.
pub fn offered(id: String, model: Dynamic) -> Option(Json) {
  let entry = {
    use name <- decode.field("displayName", decode.string)
    use context <- decode.field("maxTokens", decode.int)
    use internal <- decode.optional_field("isInternal", False, is_true())
    use disabled <- decode.optional_field("disabled", False, is_true())
    use output <- decode.optional_field(
      "maxOutputTokens",
      64_000,
      decode.one_of(decode.int, [decode.success(64_000)]),
    )
    use images <- decode.optional_field("supportsImages", False, is_true())
    use model_enum <- decode.optional_field(
      "model",
      "",
      decode.one_of(decode.string, [decode.success("")]),
    )
    decode.success(#(
      name,
      context,
      internal || disabled,
      output,
      images,
      model_enum,
    ))
  }
  case decode.run(model, entry) {
    Ok(#(name, context, excluded, output, images, model_enum)) if name != "" ->
      case excluded || id == "chat_20706" || id == "chat_23310" {
        True -> None
        False ->
          // Keys in the order the earlier Erlang map encoding wrote them.
          [
            #("context", json.int(context)),
            #("id", json.string(id)),
            #("images", json.bool(images)),
          ]
          |> list.append(case model_enum {
            "" -> []
            model_enum -> [#("modelEnum", json.string(model_enum))]
          })
          |> list.append([
            #("name", json.string(name)),
            #(
              "output",
              json.int(case output > 0 {
                True -> output
                False -> 64_000
              }),
            ),
          ])
          |> json.object
          |> Some
      }
    _ -> None
  }
}

/// Decodes any value as whether it is exactly JSON `true`.
fn is_true() -> decode.Decoder(Bool) {
  decode.one_of(decode.bool, [decode.success(False)])
}

/// Whether the cache file is missing or at least `max_age_ms` old.
fn stale(home: String, max_age_ms: Int) -> Bool {
  credential_store.stale(albedo_file.join(home, "antigravity.json"), max_age_ms)
}

/// Replaces a cache file. A failed rename is a write failure like any other.
fn store(home: String, name: String, text: String) -> Result(Nil, String) {
  albedo_file.write_private(albedo_file.join(home, name), <<text:utf8>>)
  |> result.replace_error("Antigravity model cache could not be written")
}
