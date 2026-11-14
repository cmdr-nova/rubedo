//// Read-only settings inputs for composition discovery and admission checks.
//// Both reads hold the per-home settings lock.

import albedo/harness/sdk/digest
import albedo/harness/sdk/settings_store
import albedo/harness/settings/projection
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/result
import gleam/string

/// Read configured MCP server names and their enabled flags, sorted by name.
/// A definition without `enabled` is enabled. Storage and object-decoding
/// failures return an error.
pub fn mcp_definitions(home: String) -> Result(List(#(String, Bool)), String) {
  use <- settings_store.with_lock(home)
  use <- settings_store.guarded
  let servers =
    settings_store.read(home, "extensions.json")
    |> settings_store.object("mcp", _)
    |> settings_store.object("servers", _)
  dict.to_list(servers)
  |> list.map(fn(entry) {
    let assert Ok(enabled) =
      decode.run(
        entry.1,
        decode.optional_field("enabled", True, decode.bool, decode.success),
      )
    #(entry.0, enabled)
  })
  |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  |> Ok
}

/// A hash of the redacted composition groups and their revision counters.
/// Only redacted projections and revision counters reach this public hash.
/// Write-only credentials never contribute their bytes or hashes.
pub fn composition_revision(home: String) -> Result(String, String) {
  use <- settings_store.with_lock(home)
  use <- settings_store.guarded
  let documents =
    ["extensions.json", "capabilities.json", "creds.json"]
    |> list.map(fn(file) { #(file, settings_store.read_dynamic(home, file)) })
    |> dict.from_list
  let assert Ok(groups) = projection.composition_groups(documents)
  let revisions = settings_store.read(home, "settings-revisions.json")
  let selected =
    list.map(["extensions", "mcp", "capabilities"], fn(name) {
      let assert Ok(group) = dict.get(groups, name)
      #(
        name,
        group,
        dict.get(revisions, name)
          |> result.unwrap(settings_store.to_dynamic(0)),
      )
    })
  Ok(digest.hex(digest.sha256(term_to_binary(selected))))
}

@external(erlang, "erlang", "term_to_binary")
fn term_to_binary(term: List(#(String, Dynamic, Dynamic))) -> BitArray
