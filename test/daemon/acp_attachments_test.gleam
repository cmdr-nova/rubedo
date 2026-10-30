//// Cache lifetime and stale asynchronous saves are not visible over HTTP.
//// Force replacements and callbacks in order through the real attachment actor.

import albedo/daemon/acp
import albedo/daemon/acp_attachments as attachments
import gleam/bit_array
import gleam/dict
import gleam/erlang/process
import gleam/option.{Some}
import gleeunit/should

pub fn catalogues_follow_the_accepted_overlay_test() -> Nil {
  let assert Ok(started) = attachments.start()
  let digest = acp.Digest(<<1, 2, 3>>)
  let assert Ok(Ok(#(_, generation))) = attachments.attach("session", digest)
  let server = acp.McpServer("server", "/server", [], [])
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
}

@external(erlang, "albedo_actor_call_test_support", "suspend")
fn suspend(pid: process.Pid) -> Nil

@external(erlang, "albedo_actor_call_test_support", "resume")
fn resume(pid: process.Pid) -> Nil
