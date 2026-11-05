import albedo/transfer.{type Segment, type Table}
import sqlight

/// Streams scoped rows from the caller's open SQLite snapshot into a new file.
@external(erlang, "albedo_transfer_codec", "export")
pub fn export(
  table: Table,
  owner: String,
  db: sqlight.Connection,
  sessions: List(String),
  workspace: String,
  output_path: String,
  max_bytes: Int,
) -> Result(Segment, String)

/// Checks the complete segment with memory bounded by one encoded row.
@external(erlang, "albedo_transfer_codec", "verify")
pub fn verify(path: String, segment: Segment) -> Result(Nil, String)

/// Reads at most one transfer chunk; EOF returns an empty bit array.
@external(erlang, "albedo_transfer_codec", "read_chunk")
pub fn read_chunk(path: String, offset: Int) -> Result(BitArray, String)
