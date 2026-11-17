//// What albedo can tell about the hosts it reaches over ssh, and the
//// `hosts` capability through which extensions ask. The host owns every
//// operation: core's `ssh` probes hosts and runs commands on them, and
//// core's `locations` checks and resolves workspaces there and builds the
//// capability. This module holds only the values those operations answer
//// with. robot-docs/workspaces.md, "Locations", describes them.

import albedo/harness/sdk/location.{type Location}
import gleam/option.{type Option}

/// Why a host is not ready for what a caller asked of it.
pub type Failure {
  /// ssh needs a person: a passphrase, a second factor, a new host key.
  NeedsAuth(detail: String, control: String)
  Unreachable(String)
  Unsupported(String)
  /// The probe is still running.
  Warming
}

/// What a refusal says about a host that is not ready.
pub fn describe(target: String, failure: Failure) -> String {
  case failure {
    NeedsAuth(detail, _) -> target <> " needs you to sign in: " <> detail
    Unreachable(detail) -> "can't reach " <> target <> ": " <> detail
    Unsupported(detail) -> target <> " can't run albedo's kernel: " <> detail
    Warming -> "still connecting to " <> target
  }
}

/// What a ready host's probe found.
pub type Facts {
  Facts(os: String, arch: String, home: String, cpus: Int)
}

/// A host as the cached probe last found it: its `state` (`ready`,
/// `needs_auth`, `unreachable`, `unsupported`, `probing` or `unknown`), why
/// it is not ready, what a ready one is, the control socket a person signs
/// in through, and the probe's step while it stages the bundle.
pub type Observation {
  Observation(
    target: String,
    state: String,
    detail: Option(String),
    host: Option(Facts),
    control: Option(String),
    step: Option(String),
  )
}

/// How long `Hosts.exists` waits on a host that already answered its
/// probe: one stat there.
pub const exists_ms = 5000

/// The `hosts` capability: reaching the hosts workspaces live on. Each call
/// may connect to a host other than the one the session works on, so an
/// extension declares `Hosts` to receive it.
pub type Hosts {
  Hosts(
    /// The host `[user@]host` as the cached probe found it, without
    /// starting a probe, or after starting or joining one when the second
    /// argument is `True`.
    observe: fn(String, Bool) -> Observation,
    /// Whether a workspace's folder exists. A remote one is asked on its
    /// host over the shared ControlMaster; a host not ready within the
    /// wait (in ms) answers why instead, and a wait of 0 takes only a recent
    /// probe and starts one in the background, so an unreachable folder
    /// never reads as a missing one.
    exists: fn(Location, Int) -> Result(Bool, Failure),
    /// A workspace a session can be created in or moved to: an existing
    /// absolute local directory, or a remote location. A remote `~` is
    /// resolved against that host's home, which connects to it.
    workspace: fn(String) -> Result(Location, location.Failure),
  )
}
