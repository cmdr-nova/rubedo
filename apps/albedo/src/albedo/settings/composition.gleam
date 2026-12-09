//// Read-only settings inputs for composition discovery and admission checks.
//// Both reads hold the per-home settings lock.

import albedo/settings/projection
import albedo_bytes/digest
import albedo_bytes/term_codec
import albedo_sdk/settings_store
import gleam/dict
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
  use entries <- result.map(
    dict.to_list(servers)
    |> list.try_map(fn(entry) {
      decode.run(
        entry.1,
        decode.optional_field("enabled", True, decode.bool, decode.success),
      )
      |> result.map(fn(enabled) { #(entry.0, enabled) })
      |> result.replace_error("invalid MCP server definition: " <> entry.0)
    }),
  )
  list.sort(entries, fn(a, b) { string.compare(a.0, b.0) })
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
  use groups <- result.try(
    projection.composition_groups(documents)
    |> result.replace_error("invalid settings composition groups"),
  )
  let revisions = settings_store.read(home, "settings-revisions.json")
  use selected <- result.map(
    list.try_map(["extensions", "mcp", "capabilities"], fn(name) {
      use group <- result.map(
        dict.get(groups, name)
        |> result.replace_error("missing settings group: " <> name),
      )
      #(
        name,
        group,
        dict.get(revisions, name)
          |> result.unwrap(settings_store.to_dynamic(0)),
      )
    }),
  )
  digest.hex(digest.sha256(term_codec.encode(selected)))
}
