import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo/storage/migrations/stats_hours/sql/backfill_calls.sql
pub fn backfill_calls(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO stats_hours(hour_ms,kind,name,count) SELECT t.timestamp/3600000*3600000, 'tool', c.name, COUNT(*) FROM transcript_calls c JOIN transcript t ON t.seq=c.seq JOIN sessions s ON s.id=t.session AND s.stage<>'importing' AND t.timestamp>=COALESCE(s.created_at,0) WHERE t.timestamp IS NOT NULL GROUP BY 1, 3 ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count",
    on: db,
    with: [],
  )
}

/// Generated from src/albedo/storage/migrations/stats_hours/sql/backfill_cells.sql
pub fn backfill_cells(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO stats_hours(hour_ms,kind,name,count) SELECT unixepoch(c.created_at)/3600*3600000, 'cell', '', COUNT(*) FROM cells c WHERE unixepoch(c.created_at) IS NOT NULL AND NOT EXISTS(SELECT 1 FROM sessions s WHERE s.id=c.session AND s.stage='importing') GROUP BY 1 ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count",
    on: db,
    with: [],
  )
}

/// Generated from src/albedo/storage/migrations/stats_hours/sql/backfill_sessions.sql
pub fn backfill_sessions(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO stats_hours(hour_ms,kind,name,count) SELECT created/3600000*3600000, 'session', cwd, COUNT(*) FROM ( SELECT s.cwd, COALESCE(s.created_at, s.activity_at, (SELECT t.timestamp FROM transcript t WHERE t.session=s.id AND t.timestamp IS NOT NULL ORDER BY t.seq LIMIT 1)) AS created FROM sessions s WHERE s.stage<>'importing' ) WHERE created IS NOT NULL GROUP BY 1, 3 ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count",
    on: db,
    with: [],
  )
}

/// Generated from src/albedo/storage/migrations/stats_hours/sql/backfill_transcript.sql
pub fn backfill_transcript(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO stats_hours(hour_ms,kind,name,count) SELECT hour_ms, kind, '', SUM(count) FROM ( SELECT t.timestamp/3600000*3600000 AS hour_ms, CASE WHEN t.row_class<>'user' THEN 'thought' WHEN NOT json_valid(t.row_kind) OR EXISTS(SELECT 1 FROM session_family f WHERE f.session=t.session) THEN NULL WHEN json_extract(t.row_kind,'$.kind')='said' AND json_extract(t.row_kind,'$.shown') IS NULL THEN 'typed' WHEN json_extract(t.row_kind,'$.kind')='note' AND json_extract(t.row_kind,'$.origin')='note' AND substr(json_extract(t.row_kind,'$.body'),1,36)='The user stopped this response here.' THEN 'stop' END AS kind, CASE WHEN t.row_class='user' THEN 1 ELSE t.thought_ms END AS count FROM transcript t JOIN sessions s ON s.id=t.session AND s.stage<>'importing' AND t.timestamp>=COALESCE(s.created_at,0) WHERE t.timestamp IS NOT NULL AND (t.row_class='user' AND t.row_kind IS NOT NULL OR t.thought_ms>0) ) WHERE kind IS NOT NULL GROUP BY 1, 2 ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count",
    on: db,
    with: [],
  )
}

/// Generated from src/albedo/storage/migrations/stats_hours/sql/backfill_turns.sql
pub fn backfill_turns(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO stats_hours(hour_ms,kind,name,count) SELECT hour_ms, kind, name, SUM(count) FROM ( SELECT i.started_at/3600000*3600000 AS hour_ms, 'turn' AS kind, '' AS name, 1 AS count FROM input_turns i JOIN sessions s ON s.id=i.session AND s.stage<>'importing' UNION ALL SELECT i.started_at/3600000*3600000, 'ended', i.state, 1 FROM input_turns i JOIN sessions s ON s.id=i.session AND s.stage<>'importing' WHERE i.state<>'running' ) GROUP BY 1, 2, 3 ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count",
    on: db,
    with: [],
  )
}

/// Generated from src/albedo/storage/migrations/stats_hours/sql/has_trigger.sql
pub fn has_trigger(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(EXISTS( SELECT 1 FROM sqlite_master WHERE type = 'trigger' AND name = 'transcript_stats' ) AS INTEGER) AS installed",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/storage/migrations/stats_hours/sql/maintain_stats_hours.sql
pub fn maintain_stats_hours(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/storage/migrations/stats_hours/sql/maintain_stats_hours.sql",
      "CREATE TRIGGER IF NOT EXISTS transcript_stats AFTER INSERT ON transcript WHEN NEW.timestamp IS NOT NULL AND (NEW.row_class='user' AND NEW.row_kind IS NOT NULL OR NEW.thought_ms>0) BEGIN INSERT INTO stats_hours(hour_ms,kind,name,count) SELECT hour_ms,kind,'',count FROM (SELECT NEW.timestamp/3600000*3600000 AS hour_ms,CASE WHEN NEW.row_class<>'user' THEN 'thought' WHEN NOT json_valid(NEW.row_kind) OR EXISTS(SELECT 1 FROM session_family f WHERE f.session=NEW.session) THEN NULL WHEN json_extract(NEW.row_kind,'$.kind')='said' AND json_extract(NEW.row_kind,'$.shown') IS NULL THEN 'typed' WHEN json_extract(NEW.row_kind,'$.kind')='note' AND json_extract(NEW.row_kind,'$.origin')='note' AND substr(json_extract(NEW.row_kind,'$.body'),1,36)='The user stopped this response here.' THEN 'stop' END AS kind,CASE WHEN NEW.row_class='user' THEN 1 ELSE NEW.thought_ms END AS count FROM sessions s WHERE s.id=NEW.session AND s.stage<>'importing' AND NEW.timestamp>=COALESCE(s.created_at,0)) WHERE kind IS NOT NULL ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count; END;\nCREATE TRIGGER IF NOT EXISTS transcript_calls_stats AFTER INSERT ON transcript_calls BEGIN INSERT INTO stats_hours(hour_ms,kind,name,count) SELECT t.timestamp/3600000*3600000,'tool',NEW.name,1 FROM transcript t JOIN sessions s ON s.id=t.session AND s.stage<>'importing' AND t.timestamp>=COALESCE(s.created_at,0) WHERE t.seq=NEW.seq AND t.timestamp IS NOT NULL ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count; END;\nCREATE TRIGGER IF NOT EXISTS input_turns_stats AFTER INSERT ON input_turns BEGIN INSERT INTO stats_hours(hour_ms,kind,name,count) SELECT NEW.started_at/3600000*3600000,k.kind,k.name,1 FROM (SELECT 'turn' AS kind,'' AS name UNION ALL SELECT 'ended',NEW.state WHERE NEW.state<>'running') AS k JOIN sessions s ON s.id=NEW.session AND s.stage<>'importing' WHERE true ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count; END;\nCREATE TRIGGER IF NOT EXISTS input_turns_ended_stats AFTER UPDATE OF state ON input_turns WHEN OLD.state='running' AND NEW.state<>'running' BEGIN INSERT INTO stats_hours(hour_ms,kind,name,count) SELECT NEW.started_at/3600000*3600000,'ended',NEW.state,1 FROM sessions s WHERE s.id=NEW.session AND s.stage<>'importing' ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count; END;\nCREATE TRIGGER IF NOT EXISTS cells_stats AFTER INSERT ON cells WHEN unixepoch(NEW.created_at) IS NOT NULL BEGIN INSERT INTO stats_hours(hour_ms,kind,name,count) SELECT unixepoch(NEW.created_at)/3600*3600000,'cell','',1 WHERE NOT EXISTS(SELECT 1 FROM sessions s WHERE s.id=NEW.session AND s.stage='importing') ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count; END;\nCREATE TRIGGER IF NOT EXISTS sessions_stats AFTER INSERT ON sessions WHEN NEW.stage<>'importing' BEGIN INSERT INTO stats_hours(hour_ms,kind,name,count) VALUES(COALESCE(NEW.created_at,CAST(unixepoch('subsec')*1000 AS INTEGER))/3600000*3600000,'session',NEW.cwd,1) ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count; END;",
    ),
    on: db,
  )
}
