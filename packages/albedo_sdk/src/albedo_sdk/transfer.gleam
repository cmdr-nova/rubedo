//// Versioned owner declarations and bounded transfer segments.

import albedo_sdk/generated/sql/transfer_sql
import albedo_sdk/input
import albedo_sdk/storage
import gleam/option.{type Option, None}
import gleam/result
import sqlight

/// Rows of one table a transfer carries. `filter_sql` selects them using the
/// `transfer_scope(id)`, `transfer_workspace(path)` and `transfer_images(hash)`
/// views the codec binds. A transfer carries owners in order and each
/// owner's tables as listed, and the target imports them in that order, so
/// list a table after the tables its rows refer to.
pub type Table {
  Table(name: String, version: Int, filter_sql: String)
}

/// Select rows whose session is included in the transfer.
pub const session_scope = transfer_sql.session_scope

/// A table no transfer carries, and why. Every table the daemon creates is
/// either some owner's `Table` or some owner's `Excluded`, which
/// `test/harness/daemon/transfer_coverage_test.py` checks, so a new table cannot
/// silently stay behind when its session moves.
pub type Excluded {
  Excluded(name: String, reason: String)
}

/// What a transfer reads about the sessions it carries. On a target,
/// `home` is the target's and `workspace` the destination.
pub type Scope {
  Scope(home: String, sessions: List(String), workspace: String)
}

/// A file a transfer carries, named relative to the owner's staging area.
pub type File {
  /// Read from disk at export, streamed in chunks.
  OnDisk(name: String, path: String)
  /// Already in memory, bounded by its owner.
  Contents(name: String, bytes: BitArray)
}

/// A numbering a daemon assigns: the transcript's `seq`, or one table's
/// INTEGER PRIMARY KEY. Imported numbers move by one offset per sequence.
pub type Sequence {
  Transcript
  RowId(table: String)
}

/// A column holding a number of `sequence`, shifted on import.
pub type Shift {
  Shift(table: String, column: String, sequence: Sequence)
}

/// A column whose TEXT or BLOB payload embeds sequence numbers. `rewrite`
/// gets the payload and the offset of each sequence, and answers the new one.
pub type Rewrite {
  Rewrite(
    table: String,
    column: String,
    rewrite: fn(BitArray, fn(Sequence) -> Int) -> Result(BitArray, String),
  )
}

/// Where a transfer came from: the source home's identity, the transfer id
/// and the source workspace.
pub type Origin {
  Origin(daemon: String, transfer: String, workspace: String)
}

/// A staged file, as an owner installs it on the target.
pub type Staged {
  Staged(name: String, path: String)
}

/// Binding and arrival kinds, named once for every owner and the core.
pub type TransferKind {
  Schedule
  Heartbeat
  Webhook
  Discord
  Letter
}

pub fn kind_name(kind: TransferKind) -> String {
  case kind {
    Schedule -> "schedule"
    Heartbeat -> "heartbeat"
    Webhook -> "webhook"
    Discord -> "discord"
    Letter -> "letter"
  }
}

pub fn parse_kind(name: String) -> Result(TransferKind, Nil) {
  case name {
    "schedule" -> Ok(Schedule)
    "heartbeat" -> Ok(Heartbeat)
    "webhook" -> Ok(Webhook)
    "discord" -> Ok(Discord)
    "letter" -> Ok(Letter)
    _ -> Error(Nil)
  }
}

pub const schedule = Schedule

pub const heartbeat = Heartbeat

pub const webhook = Webhook

pub const discord = Discord

/// The occurrence kind of a letter a session took (`Occurrence`).
pub const letter = Letter

/// Something an owner armed here for a session that would still act for it
/// after it moved. `new_url` is None from the owner; the core fills it from
/// `locate`, the binding's path on the target's intake listener, joined to
/// the origin the target's import status names, and hands it back to
/// `disarm`.
pub type Binding {
  Binding(
    kind: TransferKind,
    id: String,
    session: String,
    label: String,
    detail: String,
    old_url: Option(String),
    new_url: Option(String),
    locate: Option(String),
  )
}

/// Something that reached a moved session here and did not run: a schedule
/// that came due (`schedule`, its id) or a letter (its mail kind name and id).
pub type Arrival {
  Arrival(kind: TransferKind, id: String, session: String)
}

/// What a session ran on the source after its export, for the target to
/// skip: a schedule (origin its id, key the due time), a webhook event
/// (origin the hook, key the event id, detail the source's delivery id) or a
/// letter (its id; origin empty).
pub type Occurrence {
  Occurrence(
    kind: TransferKind,
    origin: String,
    key: String,
    detail: Option(String),
  )
}

pub type Adapter {
  Adapter(
    name: String,
    tables: List(Table),
    exclusions: List(Excluded),
    /// Files to carry from the source.
    files: fn(Scope) -> Result(List(File), String),
    /// Number columns to shift, payloads to rewrite on import, and
    /// `#(table, column)` secret TEXT columns redacted on export to a random
    /// `credentials` reference that names no secret, so the archive carries
    /// no secret. Anyone who reads the archive knows that value, and an older
    /// build reads such a column as the secret itself, so turn the row off
    /// with `disabled` where that value would let someone act through it.
    shifts: List(Shift),
    rewrites: List(Rewrite),
    redacted: List(#(String, String)),
    /// `#(table, column)` INTEGER flags exported as `0`, turning off a row
    /// whose secret the archive redacted. The redacted value is known to
    /// anyone who reads the archive, so a build that would read it as the
    /// secret itself must not act on the row.
    disabled: List(#(String, String)),
    /// Tables whose rows are content-addressed: a row already there is kept.
    shared: List(String),
    /// `#(table, column)` cells holding a workspace path: the source
    /// workspace, or a path under it, becomes the destination on import.
    workspaces: List(#(String, String)),
    /// Image hashes this owner's rows name, read in the export's snapshot.
    images: fn(sqlight.Connection, Scope) -> Result(List(String), String),
    /// Installs this owner's staged files on the target at activation.
    /// Answers what could not be restored, for the move's report.
    install: fn(Scope, Origin, List(Staged)) -> Result(List(String), String),
    /// What this owner armed here for the context's sessions.
    bindings: fn(BindingsContext) -> Result(List(Binding), String),
    /// Disarms one of its bindings; one already disarmed is Ok. This and
    /// `occurrences` and `refuse` receive the store scoped to the adapter's
    /// extension: `extension.transfers` scopes the handle the host passes.
    disarm: fn(storage.Storage, Binding) -> Result(Nil, String),
    /// What `sessions` received through this owner from `since_ms` on.
    occurrences: fn(storage.Storage, List(String), Int) ->
      Result(List(Occurrence), String),
    /// Disarms what brought `arrival` to a moved session: Some(what) the
    /// first time, to name in the session's note; None when it is not this
    /// owner's or was already disarmed.
    refuse: fn(storage.Storage, Arrival) -> Result(Option(String), String),
    /// An occurrence the source reported, with this owner's numbers moved to
    /// the target's by the import's offsets; others' come back unchanged.
    remap: fn(Occurrence, fn(Sequence) -> Int) -> Occurrence,
    /// Settles this owner's imported rows of the context's sessions as the
    /// import goes live, inside the activation's transaction on the
    /// connection it receives. Answers what must be set up again here, such
    /// as a moved bot's token, for the move's report. The target names it,
    /// so a move from a build that did not list it still shows it.
    activate: fn(Activation, sqlight.Connection) -> Result(List(String), String),
  )
}

/// What an owner's `activate` reads: the imported sessions, the daemon's
/// inbox, and the store. `inbox` is a capability: `extension.transfers`
/// denies it unless the adapter's extension declares `Inbox`.
pub type Activation {
  Activation(
    sessions: List(String),
    /// The daemon's inbox, for posting to the imported sessions inside the
    /// activation's transaction with `post_in` (`sdk/input`).
    inbox: input.Inbox,
    /// The store scoped to the adapter's extension. `extension.transfers`
    /// sets it before `activate` runs.
    storage: storage.Storage,
  )
}

/// What an owner's `bindings` reads: the store, the sessions that are moving,
/// and `intake_url`, which answers the address senders reach `path` at on this
/// daemon's intake listener, or `None` while it has none.
pub type BindingsContext {
  BindingsContext(
    sessions: List(String),
    intake_url: fn(String) -> Option(String),
    /// The store scoped to the adapter's extension. `extension.transfers`
    /// sets it before `bindings` runs.
    storage: storage.Storage,
  )
}

/// An owner that carries only rows, with nothing to shift or rewrite.
pub fn declare(
  name: String,
  tables: List(Table),
  exclusions: List(Excluded),
) -> Adapter {
  Adapter(
    name,
    tables,
    exclusions,
    fn(_) { Ok([]) },
    [],
    [],
    [],
    [],
    [],
    [],
    fn(_, _) { Ok([]) },
    fn(_, _, _) { Ok([]) },
    fn(_) { Ok([]) },
    fn(_, _) { Ok(Nil) },
    fn(_, _, _) { Ok([]) },
    fn(_, _) { Ok(None) },
    fn(occurrence, _) { occurrence },
    fn(_, _) { Ok([]) },
  )
}

/// The occurrence of `kind` under `origin` and `key` that the daemon a
/// session moved from ran after its export, when the import recorded one,
/// read on the caller's connection inside its transaction. It reads no
/// session's data, so it needs no capability. Core reads the table
/// (`core_tables.Transfers`).
pub fn occurred_in(
  db: storage.Storage,
  connection: sqlight.Connection,
  kind: TransferKind,
  origin: String,
  key: String,
) -> Result(Option(Occurrence), String) {
  storage.core(db).transfers.occurrence(
    connection,
    kind_name(kind),
    origin,
    key,
  )
  |> result.map(option.map(_, Occurrence(kind, origin, key, _)))
}

/// One immutable segment: a table's rows or one file, with its SHA-256.
pub type Segment {
  Segment(
    owner: String,
    name: String,
    version: Int,
    columns: List(String),
    rows: Int,
    bytes: Int,
    digest: String,
  )
}

pub const protocol = 3

pub const chunk_bytes = 524_288

pub const row_bytes = 33_554_432
