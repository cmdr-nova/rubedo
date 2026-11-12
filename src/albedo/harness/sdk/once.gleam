//// Background jobs that run at most once at a time per key.
////
//// Contract:
////
//// - `start(once, key, job)` claims the key before `job` begins. When the key
////   is already claimed it returns `Error(Nil)` and `job` never starts; there
////   is no queue and no second run after the first finishes.
//// - Keys are namespaced by the handle, so equal key strings under different
////   namespaces do not block each other. Name the namespace after the owning
////   module.
//// - The returned process runs the job and holds its claim. Killing it cancels
////   the job. A monitor retires its claim after exit; admission also removes
////   a claim only after its exact worker is dead, so
////   a caller that monitors it can start the key again once it is down. A
////   caller that dies before its job starts releases the claim too.
//// - Claims live for the daemon's lifetime in one table; keys are stored as
////   strings and never become atoms.
////
//// `start` does not wait for the job. A job's result is the job's own effect,
//// such as a cache it writes.

import gleam/erlang/process.{type Pid}

/// A namespace of single-flight keys.
pub opaque type Once {
  Once(namespace: String)
}

/// The handle for `namespace`.
pub fn new(namespace: String) -> Once {
  Once(namespace)
}

/// Runs `job` in a new process unless `key` is already running in this
/// namespace. Returns the process holding the claim when it started.
pub fn start(once: Once, key: String, job: fn() -> Nil) -> Result(Pid, Nil) {
  native_start(once.namespace, key, job)
}

@external(erlang, "albedo_sdk_once", "start")
fn native_start(
  namespace: String,
  key: String,
  job: fn() -> Nil,
) -> Result(Pid, Nil)
