//// Versioned owner declarations and bounded transfer segments.

import sqlight

/// Rows of one table a transfer carries. `filter_sql` selects them using the
/// `transfer_scope(id)`, `transfer_workspace(path)` and `transfer_images(hash)`
/// views the codec binds.
pub type Table {
  Table(
    name: String,
    version: Int,
    filter_sql: String,
    dependencies: List(String),
  )
}

/// A table no transfer carries, and why.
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

pub type Adapter {
  Adapter(
    name: String,
    tables: List(Table),
    exclusions: List(Excluded),
    /// Files to carry from the source.
    files: fn(Scope) -> Result(List(File), String),
    /// Number columns to shift, and payloads to rewrite, on import.
    shifts: List(Shift),
    rewrites: List(Rewrite),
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
    fn(_, _) { Ok([]) },
    fn(_, _, _) { Ok([]) },
  )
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

pub const protocol = 1

pub const chunk_bytes = 524_288

pub const row_bytes = 33_554_432
