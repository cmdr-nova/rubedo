//// Versioned owner declarations and bounded transfer segments.

/// Rows of one table a transfer carries. `filter_sql` selects them using the
/// `transfer_scope(id)` and `transfer_workspace(path)` views the codec binds.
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

/// What a transfer reads about the sessions it carries.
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

pub type Adapter {
  Adapter(
    name: String,
    tables: List(Table),
    exclusions: List(Excluded),
    files: fn(Scope) -> Result(List(File), String),
  )
}

/// An owner that carries only rows.
pub fn declare(
  name: String,
  tables: List(Table),
  exclusions: List(Excluded),
) -> Adapter {
  Adapter(name, tables, exclusions, fn(_) { Ok([]) })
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
