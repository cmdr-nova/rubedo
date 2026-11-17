//// Cache upgrades and byte-based advertised identifiers are compatibility
//// contracts. A live-daemon scenario cannot exercise a pre-migration cache,
//// control which atoms exist when a cache is read, or distinguish UTF-8 byte
//// sanitisation from Unicode character sanitisation.

import albedo/harness/extensions/mcp/catalogue
import gleeunit/should

@external(erlang, "albedo_mcp_catalogue_test_support", "legacy_v2_cache")
fn legacy_v2_cache() -> Bool

pub fn pre_migration_cache_retains_operations_and_header_paths_test() -> Nil {
  legacy_v2_cache() |> should.be_true
}

@external(erlang, "albedo_mcp_catalogue_test_support", "fresh_node_reads_v2_cache")
fn fresh_node_reads_v2_cache() -> Bool

pub fn fresh_node_reads_cache_before_writing_one_test() -> Nil {
  fresh_node_reads_v2_cache() |> should.be_true
}

pub fn advertised_identifiers_keep_byte_sanitisation_and_hash_inputs_test() -> Nil {
  catalogue.advertised("Server.Name", "echo/Tool", catalogue.Tool)
  |> should.equal("mcp_server_name_echo_tool_60afbfaeb3")
  catalogue.advertised("☃", "é", catalogue.Tool)
  |> should.equal("mcp_x_x_ecc8c17faa")
  catalogue.advertised(
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
    "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB",
    catalogue.Resource,
  )
  |> should.equal(
    "mcp_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa_5676ab4f97",
  )
}
