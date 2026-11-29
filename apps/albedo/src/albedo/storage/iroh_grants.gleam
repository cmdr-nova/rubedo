//// The pairing grants, opt-in flag, and chosen addresses belong to one daemon
//// home.
//// The iroh lifecycle actor is the sole reader and writer of this file.

import albedo_file
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

pub type Browser {
  Browser(id: String, name: String, paired_at: Int, last_connected_at: Int)
}

pub type Grants {
  /// `web_url` and `relay` are `None` until the user chooses an address.
  /// `automatic_relay` is the relay the daemon chose itself, `None` until it
  /// chooses one. See `albedo/lifecycle/pairing.addresses`.
  Grants(
    enabled: Bool,
    browsers: Dict(String, Browser),
    revoked: List(String),
    web_url: Option(String),
    relay: Option(String),
    automatic_relay: Option(String),
  )
}

/// The automatic choice a file without the `automatic_relay` field holds.
/// Daemons before the automatic choice wrote no such field and always used
/// this relay when none was saved, so their paired apps keep it.
pub const earlier_automatic_relay = "https://use1-1.relay.n0.iroh.link/"

/// What `load` read.
pub type Loaded {
  /// `settled` is False when the grants came from a file. A save before the
  /// restart may have renamed that file into place and then failed to sync
  /// its directory, so a crash could still bring back the file before it
  /// until `sync` succeeds once.
  Loaded(grants: Grants, settled: Bool)
}

pub fn load(home: String) -> Result(Loaded, Nil) {
  use bytes <- result.try(albedo_file.read_optional(path(home)))
  case bytes {
    None -> Ok(Loaded(Grants(False, dict.new(), [], None, None, None), True))
    Some(bytes) -> {
      use content <- result.try(bit_array.to_string(bytes))
      decode(content) |> result.map(Loaded(_, False))
    }
  }
}

/// Why `save` failed.
pub type SaveError {
  /// The file still holds the grants saved before.
  NotSaved
  /// The file holds the new grants, but a crash could still bring back the
  /// old ones until `sync` succeeds.
  NotDurable
}

/// Replaces the file with `grants` so the change survives a crash once this
/// returns `Ok`. A revoke or a disable that came back after a power loss
/// would let a removed app connect again.
pub fn save(home: String, grants: Grants) -> Result(Nil, SaveError) {
  encode(grants)
  |> bit_array.from_string
  |> albedo_file.write_private_durable(path(home), _)
  |> result.map_error(fn(error) {
    case error {
      albedo_file.NotReplaced(_) -> NotSaved
      albedo_file.NotDurable(_) -> NotDurable
    }
  })
}

/// Makes a save that returned `NotDurable` durable.
pub fn sync(home: String) -> Result(Nil, Nil) {
  albedo_file.sync_parent(path(home)) |> result.replace_error(Nil)
}

/// The file's text for `grants`. `decode` reads it back.
pub fn encode(grants: Grants) -> String {
  json.object(
    list.flatten([
      [
        #("version", json.int(1)),
        #("enabled", json.bool(grants.enabled)),
        #("browsers", json.array(dict.values(grants.browsers), browser_json)),
        #("revoked", json.array(grants.revoked, json.string)),
      ],
      chosen("web_url", grants.web_url),
      chosen("relay", grants.relay),
      // Always written, as null before a choice, because a file without
      // the field reads as `earlier_automatic_relay`.
      [
        #("automatic_relay", json.nullable(grants.automatic_relay, json.string)),
      ],
    ]),
  )
  |> json.to_string
}

/// Read the file's text. A version other than 1, or a missing or mistyped
/// field, is refused. Unknown fields are ignored. A missing
/// `automatic_relay` reads as `earlier_automatic_relay`, and null as no
/// choice yet.
pub fn decode(content: String) -> Result(Grants, Nil) {
  json.parse(content, decoder()) |> result.replace_error(Nil)
}

fn chosen(key: String, value: Option(String)) -> List(#(String, json.Json)) {
  case value {
    Some(value) -> [#(key, json.string(value))]
    None -> []
  }
}

pub fn browser_json(browser: Browser) -> json.Json {
  json.object([
    #("id", json.string(browser.id)),
    #("name", json.string(browser.name)),
    #("paired_at", json.int(browser.paired_at)),
    #("last_connected_at", json.int(browser.last_connected_at)),
  ])
}

fn decoder() -> decode.Decoder(Grants) {
  use version <- decode.field("version", decode.int)
  use _ <- decode.then(case version {
    1 -> decode.success(Nil)
    _ -> decode.failure(Nil, "signer grant version 1")
  })
  use enabled <- decode.field("enabled", decode.bool)
  use browsers <- decode.field("browsers", decode.list(browser_decoder()))
  use revoked <- decode.field("revoked", decode.list(decode.string))
  use web_url <- decode.optional_field(
    "web_url",
    None,
    decode.map(decode.string, Some),
  )
  use relay <- decode.optional_field(
    "relay",
    None,
    decode.map(decode.string, Some),
  )
  use automatic_relay <- decode.optional_field(
    "automatic_relay",
    Some(earlier_automatic_relay),
    decode.optional(decode.string),
  )
  decode.success(Grants(
    enabled,
    browsers
      |> list.map(fn(browser) { #(browser.id, browser) })
      |> dict.from_list,
    revoked,
    web_url,
    relay,
    automatic_relay,
  ))
}

fn browser_decoder() -> decode.Decoder(Browser) {
  use id <- decode.field("id", decode.string)
  use name <- decode.field("name", decode.string)
  use paired_at <- decode.field("paired_at", decode.int)
  use last_connected_at <- decode.field("last_connected_at", decode.int)
  decode.success(Browser(id, name, paired_at, last_connected_at))
}

fn path(home: String) -> String {
  albedo_file.join(home, "iroh-grants.json")
}
