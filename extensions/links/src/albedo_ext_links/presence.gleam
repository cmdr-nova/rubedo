import albedo_clock
import albedo_sdk/hosts.{type Hosts}
import albedo_sdk/location
import albedo_sdk/network_context
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/result

/// What albedo can tell about a member's folder.
pub type Presence {
  Here
  Gone
  /// Its host did not answer, so whether the folder exists is unknown.
  Unknown(target: String, why: hosts.Failure)
}

/// A remote member is asked on its host through `reach`; `wait_ms` bounds
/// the wait for a host that is not ready yet.
fn presence(reach: Hosts, member: String, wait_ms: Int) -> Presence {
  case location.parse(member) {
    Error(_) -> Here
    Ok(at) ->
      case reach.exists(at, wait_ms) {
        Ok(True) -> Here
        Ok(False) -> Gone
        Error(why) ->
          Unknown(location.ssh_target(at) |> result.unwrap(member), why)
      }
  }
}

/// Every member's presence at once, so members whose hosts are slow to answer
/// wait side by side rather than one after another. A check still running at
/// the deadline (it crashed, or the machine is starved) is ended, so no late
/// answer lands in the caller's mailbox, and reads as unreachable.
pub fn presences(
  reach: Hosts,
  members: List(String),
  wait_ms: Int,
) -> List(Presence) {
  let started =
    list.map(members, fn(member) {
      let answer = process.new_subject()
      let check =
        network_context.spawn_unlinked(fn() {
          process.send(answer, presence(reach, member, wait_ms))
        })
      #(member, answer, check)
    })
  let deadline = albedo_clock.monotonic_ms() + wait_ms + hosts.exists_ms + 1000
  list.map(started, fn(started) {
    let #(member, answer, check) = started
    process.receive(answer, int.max(0, deadline - albedo_clock.monotonic_ms()))
    |> result.lazy_unwrap(fn() {
      // nolint: albedo_process_kill -- Kills unlinked presence check worker after deadline.
      process.kill(check)
      Unknown(member, hosts.Unreachable("the check did not answer in time"))
    })
  })
}
