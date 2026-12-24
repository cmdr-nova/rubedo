/// Concurrent ownership of one home conflicts with the one-daemon E2E harness.
import albedo/lifecycle/server
import albedo/session/session_policy
import albedo/support/poll
import albedo/support/scratch
import albedo_clock
import albedo_protect
import gleam/erlang/process
import gleam/http.{Get, Patch, Post, Put}
import gleam/int
import gleam/result
import gleeunit/should

pub fn second_daemon_cannot_claim_a_held_home_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let claimed = process.new_subject()
  // A subject only delivers to the process that created it, so the owner makes
  // its own release subject and hands it back.
  process.spawn(fn() {
    let release = process.new_subject()
    process.send(claimed, #(server.claim_home(home), release))
    process.receive_forever(release)
  })
  let assert Ok(#(first, release)) = process.receive(claimed, 30_000)
  first |> should.equal(Ok(Nil))

  server.claim_home(home)
  |> result.replace_error(Nil)
  |> should.equal(Error(Nil))

  // The connection closes when the owner's resources are freed, which can land
  // just after its exit is observable, so a fresh claimant retries until a
  // deadline.
  process.send(release, Nil)
  claim_eventually(home, albedo_clock.monotonic_ms() + 30_000)
  |> should.equal(Ok(Nil))

  scratch.cleanup(root)
}

fn claim_eventually(home: String, deadline: Int) -> Result(Nil, Nil) {
  poll.until_deadline(deadline, 20, fn() {
    let reply = process.new_subject()
    process.spawn(fn() { process.send(reply, server.claim_home(home)) })
    case
      process.receive(reply, int.max(deadline - albedo_clock.monotonic_ms(), 0))
    {
      Ok(Ok(Nil)) -> Ok(Nil)
      _ -> Error(Nil)
    }
  })
}

pub fn restricted_home_seal_survives_restart_and_refuses_existing_storage_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  use <- albedo_protect.finally(after: fn() { scratch.cleanup(root) })
  assert session_policy.bind_home(home, False) == Ok(False)
  assert session_policy.bind_home(home, True) == Ok(True)
  assert session_policy.bind_home(home, False) == Ok(True)
  let _ = scratch.write(home, "rubedo-restricted-home", "bad")
  let assert Error(_) = session_policy.bind_home(home, False)
  let _ = scratch.write(root, "albedo.sqlite", "existing")
  let assert Error(_) = session_policy.bind_home(root, True)
  Nil
}

pub fn restricted_home_exposes_only_text_session_routes_test() -> Nil {
  assert session_policy.native_route(Put, ["sessions", "s", "inputs", "i"])
  assert session_policy.native_route(Get, ["sessions", "s", "configuration"])
  assert !session_policy.native_route(Patch, ["sessions", "s", "configuration"])
  assert !session_policy.native_route(Post, ["sessions", "s", "move"])
  assert !session_policy.native_route(Put, [
    "sessions",
    "s",
    "shell-commands",
    "c",
  ])
  assert !session_policy.native_route(Put, ["sessions", "s", "acp-attachment"])
  assert !session_policy.native_route(Get, ["extensions", "example"])
}
