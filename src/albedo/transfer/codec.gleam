import albedo/transfer.{type Segment, type Table}
import sqlight

/// Streams scoped rows from the caller's open SQLite snapshot into a new file.
/// `images` are the hashes the `transfer_images(hash)` view lists.
@external(erlang, "albedo_transfer_codec", "export")
pub fn export(
  table: Table,
  owner: String,
  db: sqlight.Connection,
  sessions: List(String),
  workspace: String,
  images: List(String),
  output_path: String,
  max_bytes: Int,
) -> Result(Segment, String)

/// Checks the complete segment with memory bounded by one encoded row.
@external(erlang, "albedo_transfer_codec", "verify")
pub fn verify(path: String, segment: Segment) -> Result(Nil, String)

/// Reads at most one transfer chunk; EOF returns an empty bit array.
@external(erlang, "albedo_transfer_codec", "read_chunk")
pub fn read_chunk(path: String, offset: Int) -> Result(BitArray, String)

/// Where an import or discard of one segment stands: the rows done and the
/// byte position of the next one.
pub type Cursor {
  Cursor(rows: Int, bytes: Int)
}

/// How a segment's cells change on the way in. `shifts` add an offset to a
/// number column (NULL, zero and below stay); `rewrites` replace a TEXT or
/// BLOB payload, keeping its type; a `workspaces` column holding `source`, or
/// a path under it, moves to `destination`.
pub type Changes {
  Changes(
    shifts: List(#(String, Int)),
    rewrites: List(#(String, fn(BitArray) -> Result(BitArray, String))),
    workspaces: List(String),
    source: String,
    destination: String,
  )
}

/// Reads the whole segment: the largest value in each shifted column, and,
/// when `check` is set, whether a row's unique key (shifted and rewritten
/// columns aside) already exists in `db`.
@external(erlang, "albedo_transfer_codec", "survey")
pub fn survey(
  db: sqlight.Connection,
  path: String,
  segment: Segment,
  changes: Changes,
  check: Bool,
) -> Result(#(List(#(String, Int)), Bool), String)

/// Inserts the segment's rows from `from`, at most `max_rows` of them and
/// about `max_bytes`, in the caller's transaction; `keep` keeps a row already
/// there. A nullable reference declared ON DELETE SET NULL to a row `db`
/// lacks becomes NULL.
@external(erlang, "albedo_transfer_codec", "insert")
pub fn insert(
  db: sqlight.Connection,
  path: String,
  segment: Segment,
  changes: Changes,
  keep: Bool,
  from: Cursor,
  max_rows: Int,
  max_bytes: Int,
) -> Result(Cursor, String)

/// Deletes the rows `insert` added, with the same bounds: by each row's
/// primary or first unique key, or one row equal in every column.
@external(erlang, "albedo_transfer_codec", "discard")
pub fn discard(
  db: sqlight.Connection,
  path: String,
  segment: Segment,
  changes: Changes,
  from: Cursor,
  max_rows: Int,
  max_bytes: Int,
) -> Result(Cursor, String)
