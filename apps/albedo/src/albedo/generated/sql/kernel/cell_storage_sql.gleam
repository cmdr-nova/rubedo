import albedo_sqlite
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/kernel/cell_storage/sql/bytes_by_session.sql
///   src/albedo/kernel/cell_storage/sql/bytes_with_traces_by_session.sql
///   src/albedo/kernel/cell_storage/sql/packed_bytes_by_session.sql
///   src/albedo/kernel/cell_storage/sql/packed_bytes_with_traces_by_session.sql
pub type CellBytesRow {
  CellBytesRow(session: Option(String), bytes: Int)
}

fn cell_bytes_row_decoder() -> decode.Decoder(CellBytesRow) {
  use session <- decode.field(0, decode.optional(decode.string))
  use bytes <- decode.field(1, decode.int)
  decode.success(CellBytesRow(session:, bytes:))
}

/// Generated from src/albedo/kernel/cell_storage/sql/bytes_by_session.sql
pub fn bytes_by_session(
  db db: sqlight.Connection,
) -> Result(List(CellBytesRow), String) {
  albedo_sqlite.rows(
    "SELECT c.session, COALESCE(SUM(octet_length(c.source) + COALESCE(LENGTH(c.payload), 0)), 0) AS bytes FROM cells c GROUP BY c.session",
    on: db,
    with: [],
    expecting: cell_bytes_row_decoder(),
  )
}

/// Generated from src/albedo/kernel/cell_storage/sql/bytes_with_traces_by_session.sql
pub fn bytes_with_traces_by_session(
  db db: sqlight.Connection,
) -> Result(List(CellBytesRow), String) {
  albedo_sqlite.rows(
    "SELECT c.session, COALESCE(SUM(octet_length(c.source) + COALESCE(LENGTH(c.payload), 0) + COALESCE(LENGTH(t.payload), 0)), 0) AS bytes FROM cells c LEFT JOIN cell_traces t ON t.id = c.id GROUP BY c.session",
    on: db,
    with: [],
    expecting: cell_bytes_row_decoder(),
  )
}

/// Generated from src/albedo/kernel/cell_storage/sql/delete_session.sql
pub fn delete_session(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM cell_traces WHERE id IN (SELECT id FROM cells WHERE session=?)",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/kernel/cell_storage/sql/delete_session_cells.sql
pub fn delete_session_cells(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run("DELETE FROM cells WHERE session=?", on: db, with: [
    sqlight.text(session),
  ])
}

/// Generated from src/albedo/kernel/cell_storage/sql/image_payloads.sql
pub fn image_payloads(
  db db: sqlight.Connection,
) -> Result(List(BitArray), String) {
  albedo_sqlite.rows(
    "SELECT payload AS payload FROM cells WHERE payload IS NOT NULL AND instr(payload,CAST('stored_data' AS BLOB))>0",
    on: db,
    with: [],
    expecting: decode.field(0, decode.bit_array, decode.success),
  )
}

/// Generated from src/albedo/kernel/cell_storage/sql/image_payloads_of.sql
pub type ImagePayloadsOfRow {
  ImagePayloadsOfRow(cell_id: String, payload: BitArray)
}

/// Generated from src/albedo/kernel/cell_storage/sql/image_payloads_of.sql
pub fn image_payloads_of(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(ImagePayloadsOfRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS cell_id, payload AS payload FROM cells WHERE session=@session AND payload IS NOT NULL AND instr(payload,CAST('stored_data' AS BLOB))>0",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use cell_id <- decode.field(0, decode.string)
      use payload <- decode.field(1, decode.bit_array)
      decode.success(ImagePayloadsOfRow(cell_id:, payload:))
    },
  )
}

/// Generated from src/albedo/kernel/cell_storage/sql/inline_outcome.sql
pub fn inline_outcome(
  db db: sqlight.Connection,
  id id: String,
  session session: String,
) -> Result(List(BitArray), String) {
  albedo_sqlite.rows(
    "SELECT payload AS payload FROM cells WHERE id=@id AND session=@session AND payload IS NOT NULL AND output_hash IS NULL",
    on: db,
    with: [sqlight.text(id), sqlight.text(session)],
    expecting: decode.field(0, decode.bit_array, decode.success),
  )
}

/// Generated from src/albedo/kernel/cell_storage/sql/inline_outcomes.sql
pub type InlineOutcomesRow {
  InlineOutcomesRow(position: Int, payload: BitArray)
}

/// Generated from src/albedo/kernel/cell_storage/sql/inline_outcomes.sql
pub fn inline_outcomes(
  db db: sqlight.Connection,
  wanted wanted: String,
) -> Result(List(InlineOutcomesRow), String) {
  albedo_sqlite.rows(
    "SELECT w.key AS position, c.payload AS payload FROM json_each(@wanted) w JOIN cells c ON c.id=json_extract(w.value,'$[0]') WHERE c.session=json_extract(w.value,'$[1]') AND c.payload IS NOT NULL AND c.output_hash IS NULL ORDER BY w.key",
    on: db,
    with: [sqlight.text(wanted)],
    expecting: {
      use position <- decode.field(0, decode.int)
      use payload <- decode.field(1, decode.bit_array)
      decode.success(InlineOutcomesRow(position:, payload:))
    },
  )
}

/// Generated from src/albedo/kernel/cell_storage/sql/link_outputs.sql
pub fn link_outputs(
  db db: sqlight.Connection,
  packed packed: BitArray,
  hashes hashes: BitArray,
  links links: String,
  read read: BitArray,
  bodies bodies: BitArray,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE cells SET payload=substr(@packed,l.new_at,l.new_size), output_seq=l.seq, output_hash=substr(@hashes,l.hash_at,l.hash_size) FROM ( SELECT json_extract(value,'$[0]') AS id, json_extract(value,'$[1]') AS session, json_extract(value,'$[2]') AS seq, json_extract(value,'$[3]') AS new_at, json_extract(value,'$[4]') AS new_size, json_extract(value,'$[5]') AS hash_at, json_extract(value,'$[6]') AS hash_size, json_extract(value,'$[7]') AS old_at, json_extract(value,'$[8]') AS old_size, json_extract(value,'$[9]') AS body_at, json_extract(value,'$[10]') AS body_size FROM json_each(@links) ) AS l WHERE cells.id=l.id AND cells.session=l.session AND cells.output_hash IS NULL AND cells.payload=substr(@read,l.old_at,l.old_size) AND (SELECT t.body FROM transcript_contents t WHERE t.seq=l.seq) =substr(@bodies,l.body_at,l.body_size)",
    on: db,
    with: [
      sqlight.blob(packed),
      sqlight.blob(hashes),
      sqlight.text(links),
      sqlight.blob(read),
      sqlight.blob(bodies),
    ],
  )
}

/// Generated from src/albedo/kernel/cell_storage/sql/packed_bytes_by_session.sql
pub fn packed_bytes_by_session(
  db db: sqlight.Connection,
) -> Result(List(CellBytesRow), String) {
  albedo_sqlite.rows(
    "SELECT c.session, COALESCE(SUM(COALESCE(LENGTH(c.source_frame), octet_length(c.source)) + COALESCE(LENGTH(c.payload), 0) + COALESCE(LENGTH(c.output_hash), 0) + COALESCE(LENGTH(c.output_copy), 0)), 0) AS bytes FROM cells c GROUP BY c.session",
    on: db,
    with: [],
    expecting: cell_bytes_row_decoder(),
  )
}

/// Generated from src/albedo/kernel/cell_storage/sql/packed_bytes_with_traces_by_session.sql
pub fn packed_bytes_with_traces_by_session(
  db db: sqlight.Connection,
) -> Result(List(CellBytesRow), String) {
  albedo_sqlite.rows(
    "SELECT c.session, COALESCE(SUM(COALESCE(LENGTH(c.source_frame), octet_length(c.source)) + COALESCE(LENGTH(c.payload), 0) + COALESCE(LENGTH(c.output_hash), 0) + COALESCE(LENGTH(c.output_copy), 0) + COALESCE(LENGTH(t.payload), 0)), 0) AS bytes FROM cells c LEFT JOIN cell_traces t ON t.id = c.id GROUP BY c.session",
    on: db,
    with: [],
    expecting: cell_bytes_row_decoder(),
  )
}

/// Generated from src/albedo/kernel/cell_storage/sql/payloads_of_call.sql
pub type PayloadsOfCallRow {
  PayloadsOfCallRow(id: String, payload: BitArray)
}

/// Generated from src/albedo/kernel/cell_storage/sql/payloads_of_call.sql
pub fn payloads_of_call(
  db db: sqlight.Connection,
  id id: String,
  nested_start nested_start: String,
  nested_end nested_end: String,
) -> Result(List(PayloadsOfCallRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, payload AS payload FROM cells WHERE (id = @id OR (id >= @nested_start AND id < @nested_end)) AND payload IS NOT NULL",
    on: db,
    with: [
      sqlight.text(id),
      sqlight.text(nested_start),
      sqlight.text(nested_end),
    ],
    expecting: {
      use id <- decode.field(0, decode.string)
      use payload <- decode.field(1, decode.bit_array)
      decode.success(PayloadsOfCallRow(id:, payload:))
    },
  )
}

/// Generated from src/albedo/kernel/cell_storage/sql/session_hashes.sql
pub fn session_hashes(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(BitArray), String) {
  albedo_sqlite.rows(
    "SELECT payload AS payload FROM cells WHERE session=@session AND payload IS NOT NULL AND instr(payload,CAST('stored_data' AS BLOB))>0",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.bit_array, decode.success),
  )
}

/// Generated from src/albedo/kernel/cell_storage/sql/share_output.sql
pub fn share_output(
  db db: sqlight.Connection,
  payload payload: Option(BitArray),
  seq seq: Option(Int),
  hash hash: Option(BitArray),
  id id: String,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE cells SET payload=@payload, output_seq=@seq, output_hash=@hash WHERE id=@id AND session=@session AND output_hash IS NULL",
    on: db,
    with: [
      sqlight.nullable(sqlight.blob, payload),
      sqlight.nullable(sqlight.int, seq),
      sqlight.nullable(sqlight.blob, hash),
      sqlight.text(id),
      sqlight.text(session),
    ],
  )
}

/// Generated from src/albedo/kernel/cell_storage/sql/when_cells.sql
pub fn when_cells(db db: sqlight.Connection) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT name AS name FROM sqlite_master WHERE type='table' AND name='cells'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/kernel/cell_storage/sql/write_payload.sql
pub fn write_payload(
  db db: sqlight.Connection,
  payload payload: Option(BitArray),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run("UPDATE cells SET payload=? WHERE id=?", on: db, with: [
    sqlight.nullable(sqlight.blob, payload),
    sqlight.text(id),
  ])
}
