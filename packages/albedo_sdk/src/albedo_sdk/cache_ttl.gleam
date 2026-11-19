//// The prompt-cache TTL facts supply an initial cache-warmth estimate until
//// the session's provider requests supply measurements. They are the `cache`
//// section of `model_facts`, which owns the layers, merging, and matching.
//// Values marked `folklore` or `unknown` are placeholders the ledger
//// replaces with measurements.

import albedo_sdk/model_facts.{type Match}
import albedo_sdk/profiles as configuration
import albedo_sdk/settings
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}

/// Whether a lifetime is restarted by every hit, counted from the write, or
/// left to the provider's eviction with no clock at all.
pub type Policy {
  Refresh
  Fixed
  Evict
  Unknown
}

/// Whether a lifetime counts from request start or response end.
pub type Clock {
  Request
  Response
}

/// How well the numbers are known. `Folklore` and `Unverified` are
/// placeholders the ledger replaces with measurements.
pub type Evidence {
  Documented
  Measured
  Implemented
  Folklore
  Unverified
}

/// One TTL a request can ask for, with the price of the write that buys it.
pub type Tier {
  Tier(seconds: Int, write: Option(Float))
}

/// Best-effort eviction windows: typical survival, and a bound when known.
pub type Survival {
  Survival(typical: Int, max: Option(Int))
}

pub type Entry {
  Entry(
    id: String,
    /// The layer the entry came from, as `model_facts` names it.
    layer: String,
    match: Match,
    policy: Policy,
    clock: Clock,
    tiers: Option(List(Tier)),
    /// The read-price multiplier, when the provider charges for hits.
    read: Option(Float),
    survival: Option(Survival),
    evidence: Evidence,
    source: String,
    checked: String,
    note: String,
  )
}

pub type Table =
  model_facts.Table(Entry)

/// The entries that carry cache facts, and every layer. Triggers a
/// background refresh of a stale remote copy.
pub fn table() -> Table {
  model_facts.refresh()
  model_facts.section("cache", entry_decoder())
}

/// The first entry in table order with cache facts whose match covers the
/// request.
pub fn lookup(extension: String, host: String, model: String) -> Option(Entry) {
  model_facts.first(
    table().entries,
    fn(entry) { entry.match },
    extension,
    host,
    model,
  )
}

/// The entry for a call sent through a saved profile: matched on the
/// provider extension the profile resolves to, the endpoint's host, and the
/// model.
pub fn for_call(
  profile: String,
  endpoint: String,
  model: String,
) -> Option(Entry) {
  let extension = case configuration.named(settings.home(), profile) {
    Ok(configured) -> configured.extension
    Error(_) -> ""
  }
  lookup(extension, model_facts.host(endpoint), model)
}

/// Whether the entry's lifetime counts from the send's start rather than
/// its finish; with no entry, from the finish.
pub fn from_start(entry: Option(Entry)) -> Bool {
  case entry {
    Some(entry) -> entry.clock == Request
    None -> False
  }
}

/// The lifetime of a prefix the provider caches on its own, when it has a
/// clock at all: the first tier, while the policy is one every hit restarts
/// or one counted from the write. Best-effort eviction has no clock.
pub fn clock_tier(entry: Entry) -> Option(Tier) {
  case entry.policy, entry.tiers {
    Refresh, Some([tier, ..]) | Fixed, Some([tier, ..]) -> Some(tier)
    _, _ -> None
  }
}

/// How long a call's cached prefix lives, in seconds: the shortest lifetime
/// its cache marks asked for (`marks`, in seconds), else, for a provider
/// that caches on its own, the entry's clock. `None` when neither knows,
/// since best-effort eviction keeps a prefix for as long as it likes.
pub fn lifetime(marks: List(Int), entry: Option(Entry)) -> Option(Int) {
  case list.reduce(marks, int.min) {
    Ok(seconds) -> Some(seconds)
    Error(Nil) ->
      entry
      |> option.then(clock_tier)
      |> option.map(fn(tier) { tier.seconds })
  }
}

/// Fetch the remote copy of the model facts now.
pub fn reload() -> Result(Nil, String) {
  model_facts.reload()
}

/// Reads a whole entry; its policy is in the `cache` section, beside the
/// entry's provenance.
pub fn entry_decoder() -> decode.Decoder(Entry) {
  use id <- decode.field("id", decode.string)
  use layer <- decode.field("layer", decode.string)
  use match <- decode.optional_field(
    "match",
    model_facts.anything,
    model_facts.match_decoder(),
  )
  use #(policy, clock, tiers, read, survival) <- decode.field(
    "cache",
    cache_decoder(),
  )
  use evidence <- decode.optional_field(
    "evidence",
    Unverified,
    evidence_decoder(),
  )
  use source <- decode.optional_field("source", "", decode.string)
  use checked <- decode.optional_field("checked", "", decode.string)
  use note <- decode.optional_field("note", "", decode.string)
  decode.success(Entry(
    id,
    layer,
    match,
    policy,
    clock,
    tiers,
    read,
    survival,
    evidence,
    source,
    checked,
    note,
  ))
}

fn cache_decoder() -> decode.Decoder(
  #(Policy, Clock, Option(List(Tier)), Option(Float), Option(Survival)),
) {
  use policy <- decode.field("policy", policy_decoder())
  use clock <- decode.optional_field("clock", Response, clock_decoder())
  use tiers <- decode.optional_field(
    "tiers",
    None,
    decode.optional(tiers_decoder()),
  )
  use read <- decode.optional_field("read", None, decode.optional(multiplier()))
  use survival <- decode.optional_field(
    "survival",
    None,
    decode.optional(survival_decoder()),
  )
  decode.success(#(policy, clock, tiers, read, survival))
}

fn policy_decoder() -> decode.Decoder(Policy) {
  decode.string
  |> decode.then(fn(policy) {
    case policy {
      "refresh" -> decode.success(Refresh)
      "fixed" -> decode.success(Fixed)
      "evict" -> decode.success(Evict)
      "unknown" -> decode.success(Unknown)
      _ ->
        decode.failure(Unknown, "a policy of refresh, fixed, evict or unknown")
    }
  })
}

fn clock_decoder() -> decode.Decoder(Clock) {
  decode.string
  |> decode.then(fn(clock) {
    case clock {
      "request" -> decode.success(Request)
      "response" -> decode.success(Response)
      _ -> decode.failure(Response, "a clock of request or response")
    }
  })
}

fn evidence_decoder() -> decode.Decoder(Evidence) {
  decode.string
  |> decode.then(fn(evidence) {
    case evidence {
      "documented" -> decode.success(Documented)
      "measured" -> decode.success(Measured)
      "implemented" -> decode.success(Implemented)
      "folklore" -> decode.success(Folklore)
      "unknown" -> decode.success(Unverified)
      _ ->
        decode.failure(
          Unverified,
          "evidence of documented, measured, implemented, folklore or unknown",
        )
    }
  })
}

fn tiers_decoder() -> decode.Decoder(List(Tier)) {
  decode.list(tier_decoder())
}

fn tier_decoder() -> decode.Decoder(Tier) {
  use seconds <- decode.field(
    "seconds",
    positive_int("a positive number of seconds"),
  )
  use write <- decode.optional_field(
    "write",
    None,
    decode.optional(multiplier()),
  )
  decode.success(Tier(seconds, write))
}

fn survival_decoder() -> decode.Decoder(Survival) {
  use typical <- decode.field(
    "typical",
    positive_int("a positive number of seconds"),
  )
  use max <- decode.optional_field("max", None, decode.optional(decode.int))
  decode.success(Survival(typical, max))
}

fn multiplier() -> decode.Decoder(Float) {
  decode.one_of(decode.float, or: [decode.map(decode.int, int.to_float)])
  |> decode.then(fn(value) {
    case value >. 0.0 {
      True -> decode.success(value)
      False -> decode.failure(0.0, "a positive multiplier")
    }
  })
}

fn positive_int(expected: String) -> decode.Decoder(Int) {
  decode.int
  |> decode.then(fn(value) {
    case value > 0 {
      True -> decode.success(value)
      False -> decode.failure(0, expected)
    }
  })
}

pub fn table_json(table: Table) -> Json {
  json.object([
    #("entries", json.array(table.entries, entry_json)),
    #("layers", json.array(table.layers, layer_json)),
  ])
}

pub fn entry_json(entry: Entry) -> Json {
  json.object([
    #("id", json.string(entry.id)),
    #("layer", json.string(entry.layer)),
    #("match", match_json(entry.match)),
    #("policy", json.string(policy_name(entry.policy))),
    #("clock", json.string(clock_name(entry.clock))),
    #(
      "tiers",
      optional(entry.tiers, fn(tiers) { json.array(tiers, tier_json) }),
    ),
    #("read", optional(entry.read, json.float)),
    #("survival", optional(entry.survival, survival_json)),
    #("evidence", json.string(evidence_name(entry.evidence))),
    #("source", json.string(entry.source)),
    #("checked", json.string(entry.checked)),
    #("note", json.string(entry.note)),
  ])
}

fn layer_json(layer: model_facts.Layer) -> Json {
  json.object([
    #("name", json.string(layer.name)),
    #("path", json.string(layer.path)),
    #("loaded", json.bool(layer.loaded)),
    #("error", optional(layer.error, json.string)),
  ])
}

fn match_json(match: Match) -> Json {
  let model_facts.Match(extension, host, model) = match
  json.object([
    #(
      "extension",
      optional(extension, fn(patterns) { json.array(patterns, json.string) }),
    ),
    #(
      "host",
      optional(host, fn(patterns) { json.array(patterns, json.string) }),
    ),
    #(
      "model",
      optional(model, fn(patterns) { json.array(patterns, json.string) }),
    ),
  ])
}

fn tier_json(tier: Tier) -> Json {
  json.object([
    #("seconds", json.int(tier.seconds)),
    #("write", optional(tier.write, json.float)),
  ])
}

fn survival_json(survival: Survival) -> Json {
  json.object([
    #("typical", json.int(survival.typical)),
    #("max", optional(survival.max, json.int)),
  ])
}

fn optional(value: Option(a), encode: fn(a) -> Json) -> Json {
  case value {
    Some(present) -> encode(present)
    None -> json.null()
  }
}

fn policy_name(policy: Policy) -> String {
  case policy {
    Refresh -> "refresh"
    Fixed -> "fixed"
    Evict -> "evict"
    Unknown -> "unknown"
  }
}

fn clock_name(clock: Clock) -> String {
  case clock {
    Request -> "request"
    Response -> "response"
  }
}

fn evidence_name(evidence: Evidence) -> String {
  case evidence {
    Documented -> "documented"
    Measured -> "measured"
    Implemented -> "implemented"
    Folklore -> "folklore"
    Unverified -> "unknown"
  }
}
