//// models.dev catalog: model limits, modalities, and provider endpoints.
//// The catalog is cached on disk and read locally; it is never invented.

import albedo/harness/extensions/models/catalog.{
  type LookupError, MissingModel, Unavailable,
}
import albedo/harness/sdk/extension
import albedo/harness/sdk/protect
import albedo/harness/sdk/settings
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const catalog_file = "models.json"

pub opaque type Config {
  Config(url: String, refresh_hours: Int)
}

fn url() -> settings.Setting(String) {
  settings.text(
    "url",
    "Catalog URL",
    "Where the models.dev catalog is fetched from.",
    "https://models.dev/api.json",
  )
}

fn refresh_hours() -> settings.Setting(Int) {
  settings.whole(
    "refreshHours",
    "Refresh",
    "Hours a cached catalog is used before it is fetched again in the background. 0 fetches only on /reload.",
    24,
    0,
    8760,
  )
}

pub fn config_section() -> settings.Section(Config) {
  settings.section(
    "models",
    "Model catalog (models.dev)",
    settings.ModelsAndCaching,
    [settings.field(url()), settings.field(refresh_hours())],
    {
      use url <- settings.value(url())
      use hours <- settings.value(refresh_hours())
      decode.success(Config(url, hours))
    },
    Ok,
  )
}

fn infer_reasoning_efforts(model: String) -> List(String) {
  let id = string.lowercase(model)
  let reasoning =
    string.starts_with(id, "o1")
    || string.starts_with(id, "o3")
    || string.starts_with(id, "o4")
    || string.starts_with(id, "gpt-5")
    || string.contains(id, "reasoner")
    || string.contains(id, "reasoning")
    || string.contains(id, "thinking")
  case reasoning {
    True -> ["low", "medium", "high"]
    False -> []
  }
}

fn load_config() -> Result(Config, String) {
  settings.load_section(config_section())
}

/// Refresh the cache in the background when it is missing or older than the
/// configured window. A failed fetch keeps the previous cache.
pub fn refresh() -> Nil {
  case load_config() {
    Ok(Config(url, hours)) if hours > 0 ->
      native_refresh(path(), url, hours * 3_600_000)
    _ -> Nil
  }
}

/// Fetch and atomically replace the cached catalog now, regardless of its age.
/// Unlike the opportunistic background refresh, this reports fetch failures so
/// an explicit `/reload models` never claims stale data was refreshed.
pub fn reload() -> Result(Nil, String) {
  use Config(url, _) <- result.try(load_config())
  native_reload(path(), url)
}

fn path() -> String {
  settings.home() <> "/" <> catalog_file
}

/// `endpoint` is the configured provider base url. It disambiguates a model id
/// that several catalog providers publish.
pub fn lookup(
  model: String,
  endpoint: Option(String),
) -> Option(extension.ModelInfo) {
  refresh()
  let catalog = path()
  case native_lookup(catalog, model, option.unwrap(endpoint, "")) {
    Error(MissingModel) -> {
      let efforts = infer_reasoning_efforts(model)
      case efforts {
        [] -> None
        _ ->
          Some(
            extension.ModelInfo(
              ..extension.blank_model(model, "models"),
              source: "inferred reasoning model",
              efforts: efforts,
            ),
          )
      }
    }
    Error(_) -> None
    Ok(info) -> Some(with_source(info, catalog))
  }
}

/// Exact models.dev provider namespace; avoids selecting another provider's
/// conflicting limits when the provider omits an API endpoint.
pub fn lookup_provider(
  provider: String,
  model: String,
) -> Option(extension.ModelInfo) {
  refresh()
  let catalog = path()
  case native_lookup_provider(catalog, provider, model) {
    Ok(info) -> Some(with_source(info, catalog))
    Error(_) -> None
  }
}

pub fn list(provider: String, endpoint: Option(String)) -> List(String) {
  refresh()
  native_list(path(), provider, option.unwrap(endpoint, ""))
  |> result.unwrap([])
}

/// The environment variables the cached catalog under `home` names for the
/// API keys of providers whose endpoint host matches `endpoint`. It reads the
/// cache only and never starts a refresh.
pub fn env_names(home: String, endpoint: String) -> List(String) {
  native_env_names(home <> "/" <> catalog_file, endpoint)
}

fn with_source(
  info: extension.ModelInfo,
  catalog: String,
) -> extension.ModelInfo {
  extension.ModelInfo(
    ..info,
    source: "models.dev catalog cached at "
      <> catalog
      <> "; matched by "
      <> info.source,
  )
}

const max_bytes = 33_554_432

/// Accepts a fetched catalog within the size bound, trimmed to the fields
/// lookups read.
fn accept(body: BitArray) -> Result(String, String) {
  case bit_array.byte_size(body) <= max_bytes {
    False -> Error("models catalog response is too large")
    True ->
      case protect.attempt(fn() { catalog.compact(body) }) {
        Ok(Ok(trimmed)) -> Ok(trimmed)
        _ -> Error("models catalog response is not valid")
      }
  }
}

fn native_refresh(path: String, url: String, max_age_ms: Int) -> Nil {
  cache_refresh(path, url, max_age_ms, accept)
}

fn native_reload(path: String, url: String) -> Result(Nil, String) {
  cache_reload(path, url, accept)
}

fn native_lookup(
  path: String,
  model: String,
  endpoint: String,
) -> Result(extension.ModelInfo, LookupError) {
  protect.attempt(fn() {
    case parsed(path) {
      Ok(#(index, providers)) ->
        catalog.select(
          dict.get(index, model) |> result.unwrap([]),
          providers,
          catalog.host_of(endpoint),
        )
      Error(reason) -> Error(Unavailable(reason))
    }
  })
  |> result.map_error(fn(_) { Unavailable("models catalog lookup failed") })
  |> result.flatten
}

/// A provider-owned transport must not borrow another provider's metadata
/// when a shared model id has a different context or output limit.
fn native_lookup_provider(
  path: String,
  provider: String,
  model: String,
) -> Result(extension.ModelInfo, LookupError) {
  protect.attempt(fn() {
    case parsed(path) {
      Ok(#(index, providers)) ->
        catalog.select_provider(
          dict.get(index, model) |> result.unwrap([]),
          providers,
          provider,
        )
      Error(reason) -> Error(Unavailable(reason))
    }
  })
  |> result.map_error(fn(_) { Unavailable("models catalog lookup failed") })
  |> result.flatten
}

fn native_env_names(path: String, endpoint: String) -> List(String) {
  case parsed(path) {
    Ok(#(_, providers)) ->
      catalog.env_for_host(providers, catalog.host_of(endpoint))
    Error(_) -> []
  }
}

fn native_list(
  path: String,
  provider: String,
  endpoint: String,
) -> Result(List(String), String) {
  protect.attempt(fn() {
    use #(_, providers) <- result.try(parsed(path))
    catalog.list_provider(providers, provider, catalog.host_of(endpoint))
  })
  |> result.map_error(fn(_) { "models catalog listing failed" })
  |> result.flatten
}

/// The fetch cache: a bounded download, written atomically, at most one
/// background refresh at a time.
@external(erlang, "albedo_models", "refresh")
fn cache_refresh(
  path: String,
  url: String,
  max_age_ms: Int,
  accept: fn(BitArray) -> Result(String, String),
) -> Nil

@external(erlang, "albedo_models", "reload")
fn cache_reload(
  path: String,
  url: String,
  accept: fn(BitArray) -> Result(String, String),
) -> Result(Nil, String)

/// The parsed catalog of the file's current revision: its model index and
/// its providers.
@external(erlang, "albedo_models", "catalog")
fn parsed(
  path: String,
) -> Result(
  #(Dict(String, List(catalog.Candidate)), Dict(String, catalog.Provider)),
  String,
)

/// Fills in missing fields of a ModelInfo (context tokens, max output tokens,
/// input modalities, efforts, endpoint, environment) by looking up the model
/// in the models.dev catalog. If the model is not found, the base ModelInfo
/// is returned unchanged.
pub fn complete_model(
  info: extension.ModelInfo,
  endpoint: Option(String),
) -> extension.ModelInfo {
  case lookup(info.model, endpoint) {
    Some(found) -> fill_info(info, found)
    None -> info
  }
}

fn fill_info(
  base: extension.ModelInfo,
  found: extension.ModelInfo,
) -> extension.ModelInfo {
  extension.ModelInfo(
    ..base,
    display_name: option.or(base.display_name, found.display_name),
    provider: case base.provider {
      "" -> found.provider
      p -> p
    },
    context_tokens: option.or(base.context_tokens, found.context_tokens),
    max_context_tokens: option.or(
      base.max_context_tokens,
      found.max_context_tokens,
    ),
    max_output_tokens: option.or(
      base.max_output_tokens,
      found.max_output_tokens,
    ),
    input_modalities: fallback_list(
      base.input_modalities,
      found.input_modalities,
    ),
    endpoint: option.or(base.endpoint, found.endpoint),
    environment: fallback_list(base.environment, found.environment),
    source: base.source <> "; enriched from " <> found.source,
    efforts: fallback_list(base.efforts, found.efforts),
  )
}

fn fallback_list(base: List(a), fallback: List(a)) -> List(a) {
  case base {
    [] -> fallback
    _ -> base
  }
}
