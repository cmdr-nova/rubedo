import albedo_sqlite
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo_ext_photon/ledger/sql/add_reply_kind.sql
pub fn add_reply_kind(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo_ext_photon/ledger/sql/add_reply_kind.sql",
      #("photon_replies", [
        #(
          "kind",
          "ALTER TABLE photon_replies ADD COLUMN kind TEXT NOT NULL DEFAULT 'text';",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo_ext_photon/ledger/sql/add_send_kind.sql
pub fn add_send_kind(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo_ext_photon/ledger/sql/add_send_kind.sql",
      #("photon_sends", [
        #(
          "kind",
          "ALTER TABLE photon_sends ADD COLUMN kind TEXT NOT NULL DEFAULT 'text';",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo_ext_photon/ledger/sql/advance_checkpoint.sql
pub fn advance_checkpoint(
  db db: sqlight.Connection,
  session session: String,
  server server: String,
  recipient recipient: String,
  sequence sequence: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO photon_checkpoints (session,server,recipient,sequence) VALUES(@session,@server,@recipient,@sequence) ON CONFLICT (session,server,recipient) DO UPDATE SET sequence=max(sequence,excluded.sequence)",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(server),
      sqlight.text(recipient),
      sqlight.int(sequence),
    ],
  )
}

/// Generated from src/albedo_ext_photon/ledger/sql/cursor.sql
pub fn cursor(
  db db: sqlight.Connection,
  session session: String,
  server server: String,
  recipient recipient: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT sequence FROM photon_checkpoints WHERE session=@session AND server=@server AND recipient=@recipient",
    on: db,
    with: [sqlight.text(session), sqlight.text(server), sqlight.text(recipient)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_photon/ledger/sql/delete_pending_letter.sql
pub fn delete_pending_letter(
  db db: sqlight.Connection,
  session session: String,
  server server: String,
  recipient recipient: String,
  id id: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "DELETE FROM photon_pending_reads WHERE session=@session AND server=@server AND recipient=@recipient AND letter_id=@id RETURNING CAST(1 AS INTEGER) AS \"present!\"",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(server),
      sqlight.text(recipient),
      sqlight.text(id),
    ],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_photon/ledger/sql/delete_queued.sql
pub fn delete_queued(
  db db: sqlight.Connection,
  session session: String,
  server server: String,
  recipient recipient: String,
  guid guid: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM photon_outbox WHERE session=@session AND server=@server AND recipient=@recipient AND guid=@guid",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(server),
      sqlight.text(recipient),
      sqlight.text(guid),
    ],
  )
}

/// Generated from src/albedo_ext_photon/ledger/sql/enqueue_answer.sql
pub fn enqueue_answer(
  db db: sqlight.Connection,
  text text: String,
  session session: String,
  server server: String,
  recipient recipient: String,
  guid guid: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO photon_outbox (session,server,recipient,guid,text) SELECT session,server,recipient,guid,@text FROM photon_messages WHERE session=@session AND server=@server AND recipient=@recipient AND guid=@guid AND NOT EXISTS ( SELECT CAST(1 AS INTEGER) AS \"present!\" FROM photon_replies r WHERE r.session=@session AND r.server=@server AND r.recipient=@recipient AND r.guid=@guid ) ON CONFLICT DO NOTHING",
    on: db,
    with: [
      sqlight.text(text),
      sqlight.text(session),
      sqlight.text(server),
      sqlight.text(recipient),
      sqlight.text(guid),
    ],
  )
}

/// Generated from src/albedo_ext_photon/ledger/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_photon/ledger/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS photon_checkpoints (\n      session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n      server TEXT NOT NULL, recipient TEXT NOT NULL, sequence INTEGER NOT NULL,\n      PRIMARY KEY (session, server, recipient));\n    CREATE TABLE IF NOT EXISTS photon_messages (\n      session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n      server TEXT NOT NULL, recipient TEXT NOT NULL, guid TEXT NOT NULL,\n      PRIMARY KEY (session, server, recipient, guid));\n    CREATE TABLE IF NOT EXISTS photon_replies (\n      session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n      server TEXT NOT NULL, recipient TEXT NOT NULL, guid TEXT NOT NULL,\n      kind TEXT NOT NULL DEFAULT 'text', text TEXT NOT NULL, sent_guid TEXT,\n      PRIMARY KEY (session, server, recipient, guid));\n    CREATE TABLE IF NOT EXISTS photon_reactions (\n      session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n      server TEXT NOT NULL, recipient TEXT NOT NULL, guid TEXT NOT NULL,\n      attempted_at INTEGER NOT NULL,\n      PRIMARY KEY (session, server, recipient, guid));\n    CREATE INDEX IF NOT EXISTS photon_reactions_recent\n      ON photon_reactions(session, server, recipient, attempted_at);\n    CREATE TABLE IF NOT EXISTS photon_pending_reads (\n      session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n      server TEXT NOT NULL, recipient TEXT NOT NULL, letter_id TEXT NOT NULL,\n      PRIMARY KEY (session, server, recipient));\n    CREATE TABLE IF NOT EXISTS photon_outbox (\n      session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n      server TEXT NOT NULL, recipient TEXT NOT NULL, guid TEXT NOT NULL,\n      text TEXT NOT NULL,\n      PRIMARY KEY (session, server, recipient, guid));\n    CREATE TABLE IF NOT EXISTS photon_sends (\n      session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n      server TEXT NOT NULL, recipient TEXT NOT NULL, send_key TEXT NOT NULL,\n      client_id TEXT NOT NULL, kind TEXT NOT NULL DEFAULT 'text',\n      text TEXT NOT NULL, sent_guid TEXT,\n      PRIMARY KEY (session, server, recipient, send_key));\n    CREATE TABLE IF NOT EXISTS photon_pairing (\n      id INTEGER PRIMARY KEY CHECK (id = 1),\n      generation INTEGER NOT NULL,\n      session TEXT, server TEXT, recipient TEXT);",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_photon/ledger/sql/insert_message_receipt.sql
pub fn insert_message_receipt(
  db db: sqlight.Connection,
  session session: String,
  server server: String,
  recipient recipient: String,
  guid guid: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "INSERT INTO photon_messages (session,server,recipient,guid) VALUES(@session,@server,@recipient,@guid) ON CONFLICT DO NOTHING RETURNING CAST(1 AS INTEGER) AS \"present!\"",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(server),
      sqlight.text(recipient),
      sqlight.text(guid),
    ],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_photon/ledger/sql/pairing.sql
pub type PairingRow {
  PairingRow(
    generation: Int,
    session: Option(String),
    server: Option(String),
    recipient: Option(String),
  )
}

/// Generated from src/albedo_ext_photon/ledger/sql/pairing.sql
pub fn pairing(db db: sqlight.Connection) -> Result(List(PairingRow), String) {
  albedo_sqlite.rows(
    "SELECT generation,session,server,recipient FROM photon_pairing WHERE id=1",
    on: db,
    with: [],
    expecting: {
      use generation <- decode.field(0, decode.int)
      use session <- decode.field(1, decode.optional(decode.string))
      use server <- decode.field(2, decode.optional(decode.string))
      use recipient <- decode.field(3, decode.optional(decode.string))
      decode.success(PairingRow(generation:, session:, server:, recipient:))
    },
  )
}

/// Generated from src/albedo_ext_photon/ledger/sql/previous_reply.sql
pub type PreviousReplyRow {
  PreviousReplyRow(kind: String, text: String, sent_guid: Option(String))
}

/// Generated from src/albedo_ext_photon/ledger/sql/previous_reply.sql
pub fn previous_reply(
  db db: sqlight.Connection,
  session session: String,
  server server: String,
  recipient recipient: String,
  guid guid: String,
) -> Result(List(PreviousReplyRow), String) {
  albedo_sqlite.rows(
    "SELECT kind,text,sent_guid FROM photon_replies WHERE session=@session AND server=@server AND recipient=@recipient AND guid=@guid",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(server),
      sqlight.text(recipient),
      sqlight.text(guid),
    ],
    expecting: {
      use kind <- decode.field(0, decode.string)
      use text <- decode.field(1, decode.string)
      use sent_guid <- decode.field(2, decode.optional(decode.string))
      decode.success(PreviousReplyRow(kind:, text:, sent_guid:))
    },
  )
}

/// Generated from src/albedo_ext_photon/ledger/sql/previous_send.sql
pub type PreviousSendRow {
  PreviousSendRow(kind: String, text: String, sent_guid: Option(String))
}

/// Generated from src/albedo_ext_photon/ledger/sql/previous_send.sql
pub fn previous_send(
  db db: sqlight.Connection,
  session session: String,
  server server: String,
  recipient recipient: String,
  send_key send_key: String,
) -> Result(List(PreviousSendRow), String) {
  albedo_sqlite.rows(
    "SELECT kind,text,sent_guid FROM photon_sends WHERE session=@session AND server=@server AND recipient=@recipient AND send_key=@send_key",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(server),
      sqlight.text(recipient),
      sqlight.text(send_key),
    ],
    expecting: {
      use kind <- decode.field(0, decode.string)
      use text <- decode.field(1, decode.string)
      use sent_guid <- decode.field(2, decode.optional(decode.string))
      decode.success(PreviousSendRow(kind:, text:, sent_guid:))
    },
  )
}

/// Generated from src/albedo_ext_photon/ledger/sql/publish_pairing.sql
pub fn publish_pairing(
  db db: sqlight.Connection,
  session session: Option(String),
  server server: Option(String),
  recipient recipient: Option(String),
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "INSERT INTO photon_pairing(id,generation,session,server,recipient) VALUES(1,1,@session,@server,@recipient) ON CONFLICT(id) DO UPDATE SET generation=generation+1,session=excluded.session,server=excluded.server,recipient=excluded.recipient RETURNING generation",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, session),
      sqlight.nullable(sqlight.text, server),
      sqlight.nullable(sqlight.text, recipient),
    ],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_photon/ledger/sql/queued_in.sql
pub type QueuedInRow {
  QueuedInRow(guid: String, text: String)
}

/// Generated from src/albedo_ext_photon/ledger/sql/queued_in.sql
pub fn queued_in(
  db db: sqlight.Connection,
  session session: String,
  server server: String,
  recipient recipient: String,
) -> Result(List(QueuedInRow), String) {
  albedo_sqlite.rows(
    "SELECT guid,text FROM photon_outbox WHERE session=@session AND server=@server AND recipient=@recipient ORDER BY rowid LIMIT 1",
    on: db,
    with: [sqlight.text(session), sqlight.text(server), sqlight.text(recipient)],
    expecting: {
      use guid <- decode.field(0, decode.string)
      use text <- decode.field(1, decode.string)
      decode.success(QueuedInRow(guid:, text:))
    },
  )
}

/// Generated from src/albedo_ext_photon/ledger/sql/read_pending_letter.sql
pub fn read_pending_letter(
  db db: sqlight.Connection,
  session session: String,
  server server: String,
  recipient recipient: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT letter_id FROM photon_pending_reads WHERE session=@session AND server=@server AND recipient=@recipient",
    on: db,
    with: [sqlight.text(session), sqlight.text(server), sqlight.text(recipient)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_photon/ledger/sql/record_send_sent.sql
pub fn record_send_sent(
  db db: sqlight.Connection,
  sent sent: Option(String),
  session session: String,
  server server: String,
  recipient recipient: String,
  send_key send_key: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE photon_sends SET sent_guid=@sent WHERE session=@session AND server=@server AND recipient=@recipient AND send_key=@send_key",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, sent),
      sqlight.text(session),
      sqlight.text(server),
      sqlight.text(recipient),
      sqlight.text(send_key),
    ],
  )
}

/// Generated from src/albedo_ext_photon/ledger/sql/record_sent.sql
pub fn record_sent(
  db db: sqlight.Connection,
  sent sent: Option(String),
  session session: String,
  server server: String,
  recipient recipient: String,
  guid guid: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE photon_replies SET sent_guid=@sent WHERE session=@session AND server=@server AND recipient=@recipient AND guid=@guid",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, sent),
      sqlight.text(session),
      sqlight.text(server),
      sqlight.text(recipient),
      sqlight.text(guid),
    ],
  )
}

/// Generated from src/albedo_ext_photon/ledger/sql/release_counts.sql
pub type ReleaseCountsRow {
  ReleaseCountsRow(
    outbox_rows: Int,
    pending_reads: Int,
    unconfirmed_replies: Int,
    unconfirmed_sends: Int,
  )
}

/// Generated from src/albedo_ext_photon/ledger/sql/release_counts.sql
pub fn release_counts(
  db db: sqlight.Connection,
) -> Result(List(ReleaseCountsRow), String) {
  albedo_sqlite.rows(
    "SELECT (SELECT COUNT(*) FROM photon_outbox) AS outbox_rows, (SELECT COUNT(*) FROM photon_pending_reads) AS pending_reads, (SELECT COUNT(*) FROM photon_replies WHERE sent_guid IS NULL) AS unconfirmed_replies, (SELECT COUNT(*) FROM photon_sends WHERE sent_guid IS NULL) AS unconfirmed_sends",
    on: db,
    with: [],
    expecting: {
      use outbox_rows <- decode.field(0, decode.int)
      use pending_reads <- decode.field(1, decode.int)
      use unconfirmed_replies <- decode.field(2, decode.int)
      use unconfirmed_sends <- decode.field(3, decode.int)
      decode.success(ReleaseCountsRow(
        outbox_rows:,
        pending_reads:,
        unconfirmed_replies:,
        unconfirmed_sends:,
      ))
    },
  )
}

/// Generated from src/albedo_ext_photon/ledger/sql/release_refused.sql
pub fn release_refused(
  db db: sqlight.Connection,
  session session: String,
  server server: String,
  recipient recipient: String,
  guid guid: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM photon_replies WHERE session=@session AND server=@server AND recipient=@recipient AND guid=@guid AND sent_guid IS NULL",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(server),
      sqlight.text(recipient),
      sqlight.text(guid),
    ],
  )
}

/// Generated from src/albedo_ext_photon/ledger/sql/release_refused_send.sql
pub fn release_refused_send(
  db db: sqlight.Connection,
  session session: String,
  server server: String,
  recipient recipient: String,
  send_key send_key: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM photon_sends WHERE session=@session AND server=@server AND recipient=@recipient AND send_key=@send_key AND sent_guid IS NULL",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(server),
      sqlight.text(recipient),
      sqlight.text(send_key),
    ],
  )
}

/// Generated from src/albedo_ext_photon/ledger/sql/reply_state.sql
pub type ReplyStateRow {
  ReplyStateRow(sent: Int, queued: Int)
}

/// Generated from src/albedo_ext_photon/ledger/sql/reply_state.sql
pub fn reply_state(
  db db: sqlight.Connection,
  session session: String,
  server server: String,
  recipient recipient: String,
  guid guid: Option(String),
) -> Result(List(ReplyStateRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST(EXISTS(SELECT 1 FROM photon_replies WHERE session=@session AND server=@server AND recipient=@recipient AND guid=@guid AND sent_guid IS NOT NULL) AS INTEGER) AS sent, CAST(EXISTS(SELECT 1 FROM photon_outbox WHERE session=@session AND server=@server AND recipient=@recipient) AS INTEGER) AS queued",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(server),
      sqlight.text(recipient),
      sqlight.nullable(sqlight.text, guid),
    ],
    expecting: {
      use sent <- decode.field(0, decode.int)
      use queued <- decode.field(1, decode.int)
      decode.success(ReplyStateRow(sent:, queued:))
    },
  )
}

/// Generated from src/albedo_ext_photon/ledger/sql/reserve_reaction.sql
pub fn reserve_reaction(
  db db: sqlight.Connection,
  session session: String,
  server server: String,
  recipient recipient: String,
  guid guid: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "INSERT INTO photon_reactions(session,server,recipient,guid,attempted_at) SELECT session,server,recipient,guid,unixepoch() FROM photon_messages WHERE session=@session AND server=@server AND recipient=@recipient AND guid=@guid AND NOT EXISTS ( SELECT CAST(1 AS INTEGER) AS \"present!\" FROM photon_reactions WHERE session=@session AND server=@server AND recipient=@recipient AND attempted_at > unixepoch() - 60 ) ON CONFLICT DO NOTHING RETURNING CAST(1 AS INTEGER) AS \"present!\"",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(server),
      sqlight.text(recipient),
      sqlight.text(guid),
    ],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_photon/ledger/sql/reserve_reply.sql
pub fn reserve_reply(
  db db: sqlight.Connection,
  kind kind: String,
  text text: String,
  session session: String,
  server server: String,
  recipient recipient: String,
  guid guid: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "INSERT INTO photon_replies(session,server,recipient,guid,kind,text) SELECT session,server,recipient,guid,@kind,@text FROM photon_messages WHERE session=@session AND server=@server AND recipient=@recipient AND guid=@guid ON CONFLICT DO NOTHING RETURNING CAST(1 AS INTEGER) AS present",
    on: db,
    with: [
      sqlight.text(kind),
      sqlight.text(text),
      sqlight.text(session),
      sqlight.text(server),
      sqlight.text(recipient),
      sqlight.text(guid),
    ],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_photon/ledger/sql/reserve_send.sql
pub fn reserve_send(
  db db: sqlight.Connection,
  session session: String,
  server server: String,
  recipient recipient: String,
  send_key send_key: String,
  client_id client_id: String,
  kind kind: String,
  text text: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "INSERT INTO photon_sends(session,server,recipient,send_key,client_id,kind,text) VALUES(@session,@server,@recipient,@send_key,@client_id,@kind,@text) ON CONFLICT DO NOTHING RETURNING CAST(1 AS INTEGER) AS present",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(server),
      sqlight.text(recipient),
      sqlight.text(send_key),
      sqlight.text(client_id),
      sqlight.text(kind),
      sqlight.text(text),
    ],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_photon/ledger/sql/upsert_pending_read.sql
pub fn upsert_pending_read(
  db db: sqlight.Connection,
  session session: String,
  server server: String,
  recipient recipient: String,
  key key: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO photon_pending_reads(session,server,recipient,letter_id) VALUES(@session,@server,@recipient,@key) ON CONFLICT(session,server,recipient) DO UPDATE SET letter_id=excluded.letter_id",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(server),
      sqlight.text(recipient),
      sqlight.text(key),
    ],
  )
}
