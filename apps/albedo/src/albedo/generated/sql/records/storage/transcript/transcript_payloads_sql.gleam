import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo/records/storage/transcript/transcript_payloads/sql/candidates.sql
pub type CandidatesRow {
  CandidatesRow(seq: Int, payload: BitArray)
}

/// Generated from src/albedo/records/storage/transcript/transcript_payloads/sql/candidates.sql
pub fn candidates(
  db db: sqlight.Connection,
  after after: Int,
  through through: Int,
  limit limit: Int,
  bytes bytes: Int,
) -> Result(List(CandidatesRow), String) {
  albedo_sqlite.rows(
    "SELECT seq, payload FROM transcript WHERE seq IN ( SELECT seq FROM ( SELECT seq, size, SUM(size) OVER (ORDER BY seq) AS through FROM ( SELECT seq, COALESCE(raw_bytes,length(payload)) AS size FROM transcript WHERE seq > @after AND seq <= @through AND payload_id IS NULL AND typeof(payload) = 'blob' AND COALESCE(raw_bytes,length(payload)) >= 64 ORDER BY seq LIMIT @limit ) ) WHERE through - size < @bytes ) ORDER BY seq",
    on: db,
    with: [
      sqlight.int(after),
      sqlight.int(through),
      sqlight.int(limit),
      sqlight.int(bytes),
    ],
    expecting: {
      use seq <- decode.field(0, decode.int)
      use payload <- decode.field(1, decode.bit_array)
      decode.success(CandidatesRow(seq:, payload:))
    },
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_payloads/sql/copies.sql
pub type CopiesRow {
  CopiesRow(seq: Int, original: Option(Int), size: Int)
}

/// Generated from src/albedo/records/storage/transcript/transcript_payloads/sql/copies.sql
pub fn copies(
  db db: sqlight.Connection,
  after after: Int,
  through through: Int,
  limit limit: Int,
  bytes bytes: Int,
) -> Result(List(CopiesRow), String) {
  albedo_sqlite.rows(
    "SELECT t.seq, ( SELECT COALESCE(s.payload_id, s.seq) FROM transcript_contents s WHERE s.timestamp=t.timestamp AND s.raw_bytes=t.raw_bytes AND s.seq<t.seq AND s.body=t.payload ORDER BY s.seq LIMIT 1 ) AS original, length(t.payload) AS size FROM transcript t WHERE t.seq IN ( SELECT seq FROM ( SELECT seq, size, SUM(size) OVER (ORDER BY seq) AS through FROM ( SELECT seq, raw_bytes AS size FROM transcript WHERE seq>@after AND seq<=@through AND raw_bytes IS NOT NULL AND timestamp IS NOT NULL AND payload_id IS NULL AND length(payload)>=128 ORDER BY seq LIMIT @limit ) ) WHERE through - size < @bytes ) ORDER BY t.seq",
    on: db,
    with: [
      sqlight.int(after),
      sqlight.int(through),
      sqlight.int(limit),
      sqlight.int(bytes),
    ],
    expecting: {
      use seq <- decode.field(0, decode.int)
      use original <- decode.field(1, decode.optional(decode.int))
      use size <- decode.field(2, decode.int)
      decode.success(CopiesRow(seq:, original:, size:))
    },
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_payloads/sql/index_copies.sql
pub fn index_copies(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/transcript/transcript_payloads/sql/index_copies.sql",
      "CREATE INDEX IF NOT EXISTS transcript_copy_candidates ON transcript(timestamp,raw_bytes)\nWHERE raw_bytes IS NOT NULL;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_payloads/sql/link_copies.sql
pub fn link_copies(
  db db: sqlight.Connection,
  pairs pairs: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "UPDATE transcript SET payload_id=r.original, payload=X'' FROM ( SELECT json_extract(value,'$[0]') AS seq, json_extract(value,'$[1]') AS original FROM json_each(@pairs) ) AS r WHERE transcript.seq=r.seq AND transcript.payload_id IS NULL AND transcript.payload=(SELECT payload FROM transcript_bodies WHERE id=r.original) RETURNING transcript.seq",
    on: db,
    with: [sqlight.text(pairs)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_payloads/sql/output_trigger.sql
pub fn output_trigger(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT 1 AS present FROM sqlite_schema WHERE type='trigger' AND name='cells_keep_replaced_output'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_payloads/sql/pause_rewrite_triggers.sql
pub fn pause_rewrite_triggers(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/transcript/transcript_payloads/sql/pause_rewrite_triggers.sql",
      "DROP TRIGGER transcript_rewrite_update;\nDROP TRIGGER transcript_text_update;\nDROP TRIGGER IF EXISTS cells_keep_replaced_output;\nDROP TRIGGER IF EXISTS cells_keep_deleted_output;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_payloads/sql/repack_rows.sql
pub fn repack_rows(
  db db: sqlight.Connection,
  packed packed: BitArray,
  rows rows: String,
  read read: BitArray,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE transcript SET payload=substr(@packed,r.new_at,r.new_size), raw_bytes=r.raw_bytes FROM ( SELECT json_extract(value,'$[0]') AS seq, json_extract(value,'$[1]') AS raw_bytes, json_extract(value,'$[2]') AS new_at, json_extract(value,'$[3]') AS new_size, json_extract(value,'$[4]') AS old_at, json_extract(value,'$[5]') AS old_size FROM json_each(@rows) ) AS r WHERE transcript.seq=r.seq AND transcript.payload_id IS NULL AND transcript.payload=substr(@read,r.old_at,r.old_size)",
    on: db,
    with: [sqlight.blob(packed), sqlight.text(rows), sqlight.blob(read)],
  )
}

/// Generated from src/albedo/records/storage/transcript/transcript_payloads/sql/save_originals.sql
pub fn save_originals(
  db db: sqlight.Connection,
  pairs pairs: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO transcript_bodies(id,payload) SELECT seq, payload FROM transcript WHERE payload_id IS NULL AND seq IN (SELECT json_extract(value,'$[1]') FROM json_each(@pairs))",
    on: db,
    with: [sqlight.text(pairs)],
  )
}
