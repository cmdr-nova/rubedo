import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo_ext_persistent_agent/failures/sql/delete_expired_failures.sql
pub fn delete_expired_failures(
  db db: sqlight.Connection,
  session session: String,
  cutoff_ms cutoff_ms: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM persistent_agent_failed_merge WHERE session=@session AND failed_ms<@cutoff_ms",
    on: db,
    with: [sqlight.text(session), sqlight.int(cutoff_ms)],
  )
}

/// Generated from src/albedo_ext_persistent_agent/failures/sql/delete_session.sql
pub fn delete_session(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM persistent_agent_failed_merge WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_ext_persistent_agent/failures/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_persistent_agent/failures/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS persistent_agent_failed_merge(session TEXT NOT NULL, nodes TEXT NOT NULL, failed_ms INTEGER NOT NULL, PRIMARY KEY(session, nodes));",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_persistent_agent/failures/sql/recent.sql
pub fn recent(
  db db: sqlight.Connection,
  session session: String,
  cutoff_ms cutoff_ms: Int,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT nodes FROM persistent_agent_failed_merge WHERE session=@session AND failed_ms>=@cutoff_ms",
    on: db,
    with: [sqlight.text(session), sqlight.int(cutoff_ms)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_persistent_agent/failures/sql/upsert_merge_failure.sql
pub fn upsert_merge_failure(
  db db: sqlight.Connection,
  session session: String,
  nodes_key nodes_key: String,
  now now: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO persistent_agent_failed_merge(session,nodes,failed_ms) VALUES(@session,@nodes_key,@now) ON CONFLICT(session,nodes) DO UPDATE SET failed_ms=excluded.failed_ms",
    on: db,
    with: [sqlight.text(session), sqlight.text(nodes_key), sqlight.int(now)],
  )
}
