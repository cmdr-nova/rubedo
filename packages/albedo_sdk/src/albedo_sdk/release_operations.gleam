//// Explicit release operation leases. The barrier counts lifetimes, not
//// HTTP request completion. Never mark an ambiguous external effect settled.

import gleam/erlang/process
import gleam/result

pub type Lease

/// Start once after the daemon owns its home, before extension startup.
@external(erlang, "albedo_release_operations", "start")
pub fn start() -> Result(Nil, String)

/// The caller owns the lease until confirmed completion or explicit handoff.
@external(erlang, "albedo_release_operations", "acquire")
pub fn acquire(kind: String) -> Result(Lease, String)

/// False retains a persistent uncertainty latch; it is never a clean drain.
@external(erlang, "albedo_release_operations", "finish")
pub fn finish(lease: Lease, confirmed: Bool) -> Nil

/// Nested calls may acquire children of an already admitted live operation.
/// Children have their own tracked lifetimes, even if their parent finishes.
@external(erlang, "albedo_release_operations", "with_parent")
pub fn with_parent(lease: Lease, run: fn() -> a) -> a

/// Atomically acquire before spawning, then hand ownership to the linked
/// worker before its callback can start. False means an uncertain effect.
@external(erlang, "albedo_release_operations", "spawn_tracked")
pub fn spawn_tracked(
  kind: String,
  run: fn() -> Bool,
) -> Result(process.Pid, String)

/// Enabled, marker mode, active, uncertain, durable, tracked drained, counts.
@external(erlang, "albedo_release_operations", "status")
pub fn status() -> #(Bool, String, Int, Bool, Bool, Bool, List(#(String, Int)))

/// Preserve the current parent across an explicitly carried worker.
@external(erlang, "albedo_release_operations", "carried")
pub fn carried(run: fn() -> a) -> fn() -> a

/// Gate a synchronous operation; thrown callbacks latch uncertainty.
@external(erlang, "albedo_release_operations", "run")
pub fn run(kind: String, invoke: fn() -> #(a, Bool), reject: fn() -> a) -> a

/// Result errors may follow an external effect, so conservatively latch.
pub fn run_result(
  kind: String,
  invoke: fn() -> Result(a, String),
) -> Result(a, String) {
  run(
    kind,
    fn() {
      let outcome = invoke()
      #(outcome, result.is_ok(outcome))
    },
    fn() { Error("release operation admission closed or unavailable") },
  )
}
