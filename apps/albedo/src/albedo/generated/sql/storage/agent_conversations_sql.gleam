import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo/storage/agent_conversations/sql/forget.sql
pub fn forget(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM agent_conversations WHERE session = :session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/storage/agent_conversations/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/storage/agent_conversations/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS agent_conversations(\n  session TEXT PRIMARY KEY NOT NULL REFERENCES sessions(id),\n  profile TEXT NOT NULL,\n  conversation TEXT NOT NULL,\n  token TEXT NOT NULL\n);",
    ),
    on: db,
  )
}

/// Generated from src/albedo/storage/agent_conversations/sql/load.sql
pub type LoadRow {
  LoadRow(profile: String, conversation: String, token: String)
}

/// Generated from src/albedo/storage/agent_conversations/sql/load.sql
pub fn load(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(LoadRow), String) {
  albedo_sqlite.rows(
    "SELECT profile, conversation, token FROM agent_conversations WHERE session = :session",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use profile <- decode.field(0, decode.string)
      use conversation <- decode.field(1, decode.string)
      use token <- decode.field(2, decode.string)
      decode.success(LoadRow(profile:, conversation:, token:))
    },
  )
}

/// Generated from src/albedo/storage/agent_conversations/sql/save.sql
pub fn save(
  db db: sqlight.Connection,
  session session: String,
  profile profile: String,
  conversation conversation: String,
  token token: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO agent_conversations(session,profile,conversation,token) VALUES(:session,:profile,:conversation,:token) ON CONFLICT(session) DO UPDATE SET profile=excluded.profile,conversation=excluded.conversation,token=excluded.token",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(profile),
      sqlight.text(conversation),
      sqlight.text(token),
    ],
  )
}
