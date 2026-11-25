import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo_ext_skills/loads/sql/delete_session.sql
pub fn delete_session(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM skill_loads WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_ext_skills/loads/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_skills/loads/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS skill_loads (\n session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n name TEXT NOT NULL,\n scope TEXT NOT NULL,\n source TEXT NOT NULL,\n count INTEGER NOT NULL DEFAULT 1,\n first_at INTEGER NOT NULL,\n last_at INTEGER NOT NULL,\n PRIMARY KEY(session, name)\n) WITHOUT ROWID;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_skills/loads/sql/list.sql
pub type ListRow {
  ListRow(
    name: String,
    scope: String,
    source: String,
    count: Int,
    first_at: Int,
    last_at: Int,
  )
}

/// Generated from src/albedo_ext_skills/loads/sql/list.sql
pub fn list(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(ListRow), String) {
  albedo_sqlite.rows(
    "SELECT name,scope,source,count,first_at,last_at FROM skill_loads WHERE session=@session ORDER BY first_at,name LIMIT 256",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use name <- decode.field(0, decode.string)
      use scope <- decode.field(1, decode.string)
      use source <- decode.field(2, decode.string)
      use count <- decode.field(3, decode.int)
      use first_at <- decode.field(4, decode.int)
      use last_at <- decode.field(5, decode.int)
      decode.success(ListRow(
        name:,
        scope:,
        source:,
        count:,
        first_at:,
        last_at:,
      ))
    },
  )
}

/// Generated from src/albedo_ext_skills/loads/sql/record.sql
pub fn record(
  db db: sqlight.Connection,
  session session: String,
  name name: String,
  scope scope: String,
  source source: String,
  now now: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO skill_loads(session,name,scope,source,first_at,last_at) VALUES(@session,@name,@scope,@source,@now,@now) ON CONFLICT(session,name) DO UPDATE SET count=count+1,scope=excluded.scope,source=excluded.source,last_at=excluded.last_at",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(name),
      sqlight.text(scope),
      sqlight.text(source),
      sqlight.int(now),
    ],
  )
}
