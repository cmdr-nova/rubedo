//// Antigravity's model table: limits, thinking controls, and the request
//// labels captured from the real antigravity/hub client.

import albedo_bytes/scalars
import albedo_ext_antigravity/discovery
import albedo_ext_antigravity/family.{type Family, Claude, Gemini, GptOss}
import albedo_file
import albedo_file/info as file_info
import albedo_model as types
import albedo_models_dev as models
import albedo_process/memo
import albedo_sdk/extension
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/settings
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/pair
import gleam/result
import gleam/string

pub const endpoint = "https://daily-cloudcode-pa.googleapis.com"

/// How a model is asked to think: token budgets per effort, or Google's
/// named levels. Without a requested effort a model thinks at its high end.
pub type Thinking {
  Budget(low: Int, medium: Int, high: Int)
  Level
}

pub type Model {
  Model(
    id: String,
    name: String,
    context_tokens: Int,
    max_output_tokens: Int,
    images: Bool,
    thinking: Thinking,
    /// The opaque labels.model_enum token; Claude routes need none.
    model_enum: Option(String),
    /// The backend fixes generationConfig.maxOutputTokens for these ids.
    pinned_output: Bool,
  )
}

pub fn family(model: Model) -> Family {
  family.of_id(model.id)
}

pub fn meter(model: Model) -> String {
  family.meter_name(family(model))
}

/// Claude and GPT-OSS routes correlate function calls and responses by id.
pub fn correlates_calls(model: Model) -> Bool {
  string.starts_with(model.id, "claude-")
  || string.starts_with(model.id, "gpt-oss-")
}

/// Gemini before 3 cannot carry images inside a function response.
pub fn images_in_tool_results(model: Model) -> Bool {
  case string.split(model.id, "-") {
    ["gemini", version, ..] ->
      !{ string.starts_with(version, "1") || string.starts_with(version, "2") }
    _ -> True
  }
}

const flash_budget = Budget(1000, 4000, 10_000)

const pro_budget = Budget(1001, 8192, 10_001)

const default_budget = Budget(4096, 8192, 16_384)

/// What the backend last offered, with this table's thinking hints, or the
/// table itself before the first discovery.
fn models(home: String) -> List(Model) {
  discovery.refresh(home)
  discovered(home)
}

fn decode_discovered(
  home: String,
  decoder: decode.Decoder(a),
) -> Result(a, Nil) {
  use payload <- result.try(read_discovered(home))
  decode.run(payload, decoder) |> result.replace_error(Nil)
}

fn discovered(home: String) -> List(Model) {
  let entry = {
    use id <- decode.field("id", decode.string)
    use name <- decode.field("name", decode.string)
    use context <- decode.field("context", decode.int)
    use output <- decode.field("output", decode.int)
    use images <- decode.field("images", decode.bool)
    use model_enum <- decode.optional_field(
      "modelEnum",
      None,
      decode.optional(decode.string),
    )
    let hint = hint(id)
    decode.success(Model(
      id,
      name,
      context,
      output,
      images,
      hint.thinking,
      model_enum,
      hint.pinned_output,
    ))
  }
  decode_discovered(home, decode.at(["models"], decode.list(entry)))
  |> result.unwrap([])
}

/// The tier each variant id suffix names; Antigravity's extra-low is minimal.
const effort_suffixes = [
  #("-extra-low", types.Minimal),
  #("-low", types.Low),
  #("-medium", types.Medium),
  #("-xhigh", types.XHigh),
  #("-high", types.High),
]

const display_effort_suffixes = [
  " (extra low)",
  " (extra-low)",
  " (minimal)",
  " (low)",
  " (medium)",
  " (high)",
  " (xhigh)",
  " (extra high)",
  " (extra-high)",
  " (max)",
]

fn base_display_name(name: String) -> Option(String) {
  let trimmed = string.trim(name)
  let lower = string.lowercase(trimmed)
  let cleaned =
    list.find_map(display_effort_suffixes, fn(suffix) {
      case string.ends_with(lower, suffix) {
        True -> {
          let stripped =
            scalars.take(
              trimmed,
              scalars.length(trimmed) - scalars.length(suffix),
            )
            |> string.trim
          case stripped {
            "" -> Error(Nil)
            _ -> Ok(stripped)
          }
        }
        False -> Error(Nil)
      }
    })
    |> result.unwrap(trimmed)
  case cleaned {
    "" -> None
    _ -> Some(cleaned)
  }
}

/// Splits a model id into its base model id and effort tier.
/// Maps "gemini-pro-agent" to base "gemini-3.1-pro" and effort "high".
fn split_id(id: String) -> #(String, Option(types.Effort)) {
  case id {
    "gemini-pro-agent" -> #("gemini-3.1-pro", Some(types.High))
    _ ->
      list.find_map(effort_suffixes, fn(pair) {
        case string.ends_with(id, pair.0) {
          True ->
            Ok(#(
              scalars.take(id, scalars.length(id) - scalars.length(pair.0)),
              Some(pair.1),
            ))
          False -> Error(Nil)
        }
      })
      |> result.unwrap(#(id, None))
  }
}

/// The model a variant id is an effort tier of: `gemini-4-argon-medium` and
/// `gemini-4-argon-high` are both `gemini-4-argon`.
pub fn base_id(id: String) -> String {
  split_id(id).0
}

/// The effort tier a variant id names, if it names one.
pub fn variant_effort(model: Model) -> Option(types.Effort) {
  split_id(model.id).1
}

/// `request` at the tier `id`'s model lists nearest the effort it asks for.
/// A model listing no tiers takes the effort as asked: every effort has a
/// thinking setting.
pub fn within_tiers(
  home: String,
  id: String,
  request: types.Request,
) -> types.Request {
  case available_efforts(home, id) {
    [] -> request
    tiers -> types.within_efforts(request, tiers)
  }
}

/// Available reasoning efforts for a base or variant model id.
fn available_efforts(home: String, id: String) -> List(types.Effort) {
  let #(base_id, _) = split_id(renamed(home, id))
  models(home)
  |> list.filter_map(fn(m) {
    let #(b, e) = split_id(m.id)
    case b == base_id {
      True -> option.to_result(e, Nil)
      False -> Error(Nil)
    }
  })
  |> list.unique
  |> list.sort(types.compare_effort)
}

/// Base model ids discovered from Antigravity, deduplicated while preserving
/// first-seen order.
fn base_model_ids(home: String) -> List(String) {
  models(home)
  |> list.map(fn(m) { split_id(m.id).0 })
  |> list.unique
}

/// Resolves a base or variant model id and optional effort to an exact backend Model variant.
///
/// A Gemini variant is a preset of one model whose thinking the request sets
/// itself, but Cloud Code caches each variant apart, so the effort never moves
/// a Gemini id: a switch would re-read the whole history uncached.
pub fn resolve_variant(
  home: String,
  id: String,
  effort: Option(types.Effort),
) -> Model {
  let all = models(home)
  let ren = renamed(home, id)
  let #(base_id, id_effort) = split_id(ren)
  let target_effort = case family.of_id(base_id) {
    Gemini -> id_effort
    Claude | GptOss -> option.or(effort, id_effort)
  }
  let variants =
    list.filter_map(all, fn(m) {
      let #(b, e) = split_id(m.id)
      case b == base_id {
        True -> Ok(#(e, m))
        False -> Error(Nil)
      }
    })
  case variants {
    [] ->
      case list.find(all, fn(m) { m.id == ren }) {
        Ok(m) -> m
        Error(_) -> hint(ren)
      }
    _ -> {
      let tiers =
        list.filter_map(variants, fn(p) { option.to_result(p.0, Nil) })
      option.lazy_or(target_effort, fn() { extension.default_effort(tiers) })
      |> option.unwrap(types.Medium)
      |> types.nearest_effort(tiers)
      |> list.key_find(variants, _)
      |> result.lazy_or(fn() { list.first(variants) |> result.map(pair.second) })
      |> result.unwrap(hint(ren))
    }
  }
}

/// A retired id follows the backend's rename, so saved profiles keep working.
pub fn model(home: String, id: String, effort: Option(types.Effort)) -> Model {
  let id = renamed(home, id)
  resolve_variant(home, id, effort)
}

fn renamed(home: String, id: String) -> String {
  decode_discovered(home, decode.at(["renamed", id], decode.string))
  |> result.unwrap(id)
}

/// An inferred model from its family so a newly released id
/// still gets the right thinking control.
fn hint(id: String) -> Model {
  Model(id, id, 200_000, 64_000, True, infer_thinking(id), None, False)
}

fn infer_thinking(id: String) -> Thinking {
  let id = string.lowercase(id)
  case thinks_in_levels(id) {
    True -> Level
    False ->
      case
        string.starts_with(id, "gemini-3-")
        || string.starts_with(id, "gemini-3.")
      {
        True ->
          case string.contains(id, "flash") {
            True -> flash_budget
            False -> pro_budget
          }
        False -> default_budget
      }
  }
}

/// Gemini moved from token budgets to named levels with 3 Pro, 3.1 Flash Lite,
/// 3.6 Flash, and every model from 4 on. A later Flash still takes a budget,
/// but only as a rough level: 3.8 Flash thinks the same at 4000 as at 10000.
fn thinks_in_levels(id: String) -> Bool {
  case string.split(id, "-") {
    ["gemini", "3", "pro", ..] | ["gemini", "3.1", "flash", "lite", ..] -> True
    ["gemini", version, family, ..] ->
      case list.map(string.split(version, "."), int.parse) {
        [Ok(major), ..] if major >= 4 -> True
        [Ok(3), Ok(minor)] -> family == "flash" && minor >= 6
        _ -> False
      }
    _ -> False
  }
}

pub fn catalog() -> extension.ModelCatalog {
  extension.ModelCatalog(lookup, list_models, None)
}

/// Answers only for the Antigravity endpoint, so models.dev keeps every
/// other provider's facts for a shared id such as claude-sonnet-4-6.
fn lookup(id: String, at: Option(String)) -> Option(extension.ModelInfo) {
  use <- bool.guard(
    case at {
      Some(url) -> string.remove_suffix(url, "/") != endpoint
      None -> False
    },
    None,
  )
  lookup_in(settings.home(), id)
  |> option.map(models.complete_model(_, at))
}

pub fn lookup_in(home: String, id: String) -> Option(extension.ModelInfo) {
  let ren = renamed(home, id)
  let #(base_id, id_effort) = split_id(ren)
  let all = models(home)
  let matches_base = list.any(all, fn(m) { split_id(m.id).0 == base_id })
  let matches_raw = list.any(all, fn(m) { m.id == id || m.id == ren })
  use <- bool.guard(!matches_base && !matches_raw, None)
  let efforts = available_efforts(home, base_id)
  let variant = resolve_variant(home, id, None)
  Some(
    extension.ModelInfo(
      ..extension.blank_model(base_id, "antigravity"),
      display_name: list.find(all, fn(model) { split_id(model.id).0 == base_id })
        |> option.from_result
        |> option.then(fn(model) { base_display_name(model.name) }),
      context_tokens: Some(variant.context_tokens),
      max_output_tokens: Some(variant.max_output_tokens),
      // discovery only names images. audio and video are listed by hand.
      input_modalities: case variant.images, family(variant) {
        False, _ -> ["text"]
        True, family.Gemini -> ["text", "image", "audio", "video"]
        True, _ -> ["text", "image"]
      },
      endpoint: Some(endpoint),
      source: "antigravity model discovery cached in " <> home,
      efforts: efforts,
      // An id naming its tier keeps it; otherwise Albedo's default, high.
        default_effort: option.lazy_or(id_effort, fn() {
          extension.albedo_default_effort(efforts)
        })
        |> option.unwrap(types.High)
        |> Some,
      default_effort_source: "albedo",
    ),
  )
}

/// Deduplicated base model ids from discovery, which also rewrites the facts
/// requests read; the built-in table until discovery lands.
fn list_models(
  provider: String,
  _endpoint: Option(String),
  _keys: KeyEnvironment,
) -> extension.Listing {
  case provider {
    "antigravity" -> {
      let home = settings.home()
      extension.Remote(
        "antigravity",
        fn() {
          discovery.reload(home) |> result.map(fn(_) { base_model_ids(home) })
        },
        base_model_ids(home),
      )
    }
    _ -> extension.Unlisted
  }
}

fn read_discovered(home: String) -> Result(Dynamic, Nil) {
  let path = albedo_file.join(home, "antigravity.json")
  use info <- result.try(file_info.read(path) |> result.replace_error(Nil))
  let key =
    path
    <> "\u{0000}"
    <> int.to_string(info.mtime)
    <> ":"
    <> int.to_string(info.size)
    <> ":"
    <> int.to_string(info.inode)
  let cache = memo.new("antigravity/discovery", decode.dynamic)
  case memo.get(cache, key) {
    Ok(payload) -> Ok(payload)
    Error(Nil) -> {
      use bytes <- result.try(albedo_file.read(path))
      use payload <- result.map(
        json.parse_bits(bytes, decode.dynamic) |> result.replace_error(Nil),
      )
      memo.put_for(cache, key, payload, 300_000)
      payload
    }
  }
}
