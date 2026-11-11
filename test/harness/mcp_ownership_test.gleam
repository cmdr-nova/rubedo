//// Process gates catch ownership loss between MCP allocation and adoption, and
//// blocked dial/refresh teardown. E2E cannot order those internal boundaries.

import gleeunit/should

@external(erlang, "albedo_mcp_ownership_test_support", "cold_ownership")
fn cold_ownership() -> Bool

@external(erlang, "albedo_mcp_ownership_test_support", "connector_attempts")
fn connector_attempts() -> Bool

pub fn cold_clients_and_adopted_connectors_close_their_stdio_ports_test() -> Nil {
  cold_ownership() |> should.be_true
}

pub fn failed_dial_and_close_settle_waiters_and_stop_callbacks_test() -> Nil {
  connector_attempts() |> should.be_true
}
