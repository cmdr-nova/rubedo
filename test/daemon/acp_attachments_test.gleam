//// Cache lifetime and stale asynchronous saves are not visible over HTTP.
//// Force replacements, deletion claims and callbacks through the real actor.

import albedo/daemon/acp
import albedo/daemon/acp_attachments as attachments
import albedo/daemon/core_store
import albedo/daemon/family
import albedo/harness/sdk/editor_mcp
import albedo/harness/sdk/store
import gleam/bit_array
import gleam/dict
import gleam/dynamic
import gleam/erlang/process
import gleam/option.{None, Some}
import gleeunit/should

pub fn catalogues_follow_the_accepted_overlay_test() -> Nil {
  let ledger = session_store()
  let assert Ok(started) = attachments.start()
  let digest = acp.Digest(<<1, 2, 3>>)
  let assert Ok(Ok(#(_, generation))) =
    attachments.attach(ledger, "session", digest)
  let server = editor_mcp.McpServer("server", "/server", [], [])
  let first = [#("server", "first", bit_array.from_string("first"))]
  let completed = process.new_subject()
  suspend(started.pid)
  process.spawn_unlinked(fn() {
    process.send(
      completed,
      attachments.publish("session", digest, generation, [server], first),
    )
  })
  // The old finite call failed after five seconds even though installation
  // remained queued. Publication must hold its caller until a definite result.
  let delayed = process.receive(completed, 5100)
  resume(started.pid)
  delayed |> should.be_error
  let assert Ok(Ok(Ok(old))) = process.receive(completed, 2000)
  let assert Ok(Ok(_)) =
    attachments.publish("session", digest, generation, [], [])
  let current = [#("server", "current", bit_array.from_string("current"))]
  let assert Ok(Ok(installed)) =
    attachments.publish("session", digest, generation, [server], current)
  attachments.save_catalogue(
    "session",
    old.revision,
    "server",
    "first",
    bit_array.from_string("late"),
  )
  attachments.save_catalogue(
    "session",
    installed.revision,
    "server",
    "unvalidated",
    bit_array.from_string("invalid"),
  )
  // This synchronous read is the barrier after both asynchronous saves.
  let assert #(_, Some(overlay)) = attachments.read("session")
  dict.to_list(overlay.catalogues)
  |> should.equal([#(#("server", "current"), bit_array.from_string("current"))])
  attachments.release("session", digest) |> should.be_ok
  let #(_, kept) = attachments.read("session")
  kept |> should.equal(Some(overlay))
  process.unlink(started.pid)
  process.kill(started.pid)
  store.close(ledger)
}

pub fn cleanup_claim_excludes_later_attachments_test() -> Nil {
  let ledger = session_store()
  let assert Ok(started) = attachments.start()
  let digest = acp.Digest(<<4, 5, 6>>)
  let assert Ok(Ok(_)) = attachments.attach(ledger, "session", digest)
  attachments.claim_unused("session", ledger, 1, "cleanup")
  |> should.equal(Ok(None))
  let assert Ok(_) = attachments.release("session", digest)
  let assert Ok(Some(claim)) =
    attachments.claim_unused("session", ledger, 1, "cleanup")
  let assert Ok(Error(attachments.SessionUnavailable(_))) =
    attachments.attach(ledger, "session", digest)
  let assert Ok(_) = family.release_deletion(ledger, claim)
  let assert Ok(Ok(_)) = attachments.attach(ledger, "session", digest)
  process.unlink(started.pid)
  process.kill(started.pid)
  store.close(ledger)
}

pub fn interrupted_cleanup_releases_its_committed_claim_test() -> Nil {
  let ledger = session_store()
  let assert Ok(started) = attachments.start()
  // A committed claim can outlive its owner before the caller receives it.
  let assert Ok(Some(_)) =
    family.claim_unused_acp(ledger, "session", 1, "cleanup")
  let monitor = process.monitor(started.pid)
  process.unlink(started.pid)
  process.kill(started.pid)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(5000)
  attachments.claim_unused("session", ledger, 1, "cleanup") |> should.be_error
  store.query(ledger, family.open_in(_, "session"))
  |> should.equal(Ok(Nil))
  store.close(ledger)
}

fn session_store() -> store.Store {
  let assert Ok(ledger) =
    store.start(
      ":memory:",
      "CREATE TABLE sessions(id TEXT PRIMARY KEY, deletion_id TEXT, acp INTEGER, input_order INTEGER, created_at INTEGER); CREATE TABLE transcript(session TEXT); CREATE TABLE session_family(parent TEXT); INSERT INTO sessions VALUES('session',NULL,1,0,0);",
      core_store.tables(),
    )
  ledger
}

fn suspend(pid: process.Pid) -> Nil {
  let _ = sys_suspend(pid)
  Nil
}

fn resume(pid: process.Pid) -> Nil {
  let _ = sys_resume(pid)
  Nil
}

/// `sys:suspend/1` answers `ok`, which no caller reads.
@external(erlang, "sys", "suspend")
fn sys_suspend(pid: process.Pid) -> dynamic.Dynamic

/// `sys:resume/1` answers `ok`, which no caller reads.
@external(erlang, "sys", "resume")
fn sys_resume(pid: process.Pid) -> dynamic.Dynamic
