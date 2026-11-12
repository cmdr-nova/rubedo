//// Supported family observations and ownership operations. Persistence and
//// family revision authority remain with the daemon.

import albedo/daemon/family
import albedo/daemon/store
import albedo/harness/sdk/session_identity as identity
import gleam/option.{type Option}

/// Create or upgrade the daemon-owned family tables. Used during installation,
/// not for each family lookup. Storage failures propagate.
pub fn initialise(db: store.Store) -> Result(Nil, String) {
  family.initialise(db)
}

/// Validate a family address of 1 to 32 lowercase ASCII letters, digits,
/// hyphens, or underscores. Reject the reserved names parent, self, and all.
pub fn valid_name(name: String) -> Result(Nil, String) {
  family.valid_name(name)
}

/// Read the session ID that started a peer. Missing sessions and sessions
/// without a recorded initiator return `None`; database failures return errors.
pub fn started_by(
  db: store.Store,
  session: String,
) -> Result(Option(String), String) {
  family.started_by(db, session)
}

/// Whether `caller` is the target's parent or started it as a peer.
/// Lookup failures do not grant ownership.
pub fn owns(db: store.Store, caller: String, target: String) -> Bool {
  family.owns(db, caller, target)
}

/// Read free-form role metadata, or an empty string if the session is absent.
pub fn role(db: store.Store, session: String) -> Result(String, String) {
  family.role(db, session)
}

/// Trim and save role metadata. Reject more than 512 Unicode scalar values.
/// This updates an existing session and does not create one.
pub fn set_role(
  db: store.Store,
  session: String,
  value: String,
) -> Result(Nil, String) {
  family.set_role(db, session, value)
}

/// Read a child's family membership, or `None` when there is no family row.
pub fn get(
  db: store.Store,
  session: String,
) -> Result(Option(identity.Member), String) {
  family.get(db, session)
}

/// Trim and save the command that must pass before a child answers its parent.
/// Reject more than 4096 Unicode scalar values. An empty command clears it.
pub fn set_verifier(
  db: store.Store,
  session: String,
  command: String,
) -> Result(Nil, String) {
  family.set_verifier(db, session, command)
}

/// Read the child's effective workspace and verifier as `#(cwd, command)`.
/// Return `None` when no nonempty verifier is recorded.
pub fn verifier(
  db: store.Store,
  session: String,
) -> Result(Option(#(String, String)), String) {
  family.verifier(db, session)
}

/// List a parent's children in creation order, including closed children.
pub fn children(
  db: store.Store,
  parent: String,
) -> Result(List(identity.Member), String) {
  family.children(db, parent)
}

/// Read whether a child or peer is closed. A missing session returns an error.
pub fn closed(db: store.Store, session: String) -> Result(Bool, String) {
  family.closed(db, session)
}

/// Resolve a local address relative to `caller`: parent, a session ID,
/// or a child, sibling, or parent name. Return an error for an unresolved address.
pub fn resolve(
  db: store.Store,
  caller: String,
  to: String,
) -> Result(identity.Address, String) {
  family.resolve(db, caller, to)
}

/// Resolve a local address, then remote relatives and correspondents.
/// Return the local address or the destination daemon identity and host.
pub fn locate(
  db: store.Store,
  caller: String,
  to: String,
) -> Result(identity.Destination, String) {
  family.locate(db, caller, to)
}

/// Look up a remote relative or correspondent by parent, name, or session ID.
/// Return `None` when no matching remote address is recorded.
pub fn remote(
  db: store.Store,
  caller: String,
  to: String,
) -> Result(Option(identity.Stub), String) {
  family.remote(db, caller, to)
}

/// Return the family display name, or a root session's name or title.
/// This is display metadata, not a stable identifier.
pub fn name_of(db: store.Store, session: String) -> String {
  family.name_of(db, session)
}
