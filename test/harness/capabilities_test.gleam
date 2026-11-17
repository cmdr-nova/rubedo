//// A loaded selection must remain stable across a concurrent file replacement.
//// E2E cannot deterministically replace preferences between two selection checks.

import albedo/daemon/core_store
import albedo/harness/capability_preferences
import albedo/harness/sdk/capabilities
import albedo/harness/sdk/storage
import albedo/harness/sdk/store
import gleam/option.{None, Some}
import gleeunit/should
import sqlight

@external(erlang, "albedo_skills_test_support", "fixture")
fn fixture() -> #(String, String, String)

@external(erlang, "albedo_skills_test_support", "write")
fn write(base: String, relative: String, content: String) -> String

@external(erlang, "albedo_skills_test_support", "cleanup")
fn cleanup(root: String) -> Nil

pub fn selection_snapshot_survives_replacement_test() -> Nil {
  let #(root, _, home) = fixture()
  let assert Ok(ledger) =
    store.start(
      root <> "/preferences.db",
      "CREATE TABLE session_selection(session TEXT,kind TEXT,preference_key TEXT,enabled INTEGER)",
      core_store.tables(),
    )
  let _ =
    write(
      home,
      "capabilities.json",
      "{\"global\":{\"skills\":{\"demo\":false}}}",
    )
  let assert Ok(snapshot) =
    capability_preferences.load(home, Some(#(storage.host(ledger), "session")))
  capabilities.enabled(snapshot, capabilities.Skills, "demo")
  |> should.equal(Ok(False))
  let _ =
    write(
      home,
      "capabilities.json",
      "{\"global\":{\"skills\":{\"demo\":true}}}",
    )
  capabilities.enabled(snapshot, capabilities.Skills, "demo")
  |> should.equal(Ok(False))
  let assert Ok(updated) =
    capability_preferences.load(home, Some(#(storage.host(ledger), "session")))
  capabilities.enabled(updated, capabilities.Skills, "demo")
  |> should.equal(Ok(True))
  let assert Ok(_) =
    store.write(ledger, "INSERT INTO session_selection VALUES(?,?,?,?)", [
      sqlight.text("session"),
      sqlight.text(capabilities.kind_name(capabilities.Skills)),
      sqlight.text("demo"),
      sqlight.int(0),
    ])
  capabilities.enabled(updated, capabilities.Skills, "demo")
  |> should.equal(Ok(True))
  let assert Ok(overridden) =
    capability_preferences.load(home, Some(#(storage.host(ledger), "session")))
  capabilities.enabled(overridden, capabilities.Skills, "demo")
  |> should.equal(Ok(False))
  let _ = write(home, "capabilities.json", "invalid json")
  let assert Ok(unscoped) = capability_preferences.load(home, None)
  capabilities.enabled(unscoped, capabilities.Skills, "demo")
  |> should.equal(Ok(True))
  store.close(ledger)
  cleanup(root)
}
