import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo_ext_honcho/ledger/sql/advance.sql
pub fn advance(
  db db: sqlight.Connection,
  through through: Int,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE honcho_bindings SET cursor=@through WHERE session=@session",
    on: db,
    with: [sqlight.int(through), sqlight.text(session)],
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/advance_backfill.sql
pub fn advance_backfill(
  db db: sqlight.Connection,
  through through: Int,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE honcho_bindings SET backfill_cursor=@through WHERE session=@session",
    on: db,
    with: [sqlight.int(through), sqlight.text(session)],
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/attempt.sql
pub fn attempt(
  db db: sqlight.Connection,
  attempted attempted: Int,
  session session: String,
  key key: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE honcho_outbox SET attempted=@attempted WHERE session=@session AND source_key=@key",
    on: db,
    with: [sqlight.int(attempted), sqlight.text(session), sqlight.text(key)],
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/backfill.sql
pub fn backfill(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE honcho_bindings SET backfill_cursor=floor_seq WHERE session=@session AND backfill_cursor=-1",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/bind.sql
pub fn bind(
  db db: sqlight.Connection,
  session session: String,
  token token: String,
  endpoint endpoint: String,
  workspace workspace: String,
  human human: String,
  assistant assistant: String,
  remote remote: String,
  cursor cursor: Int,
  floor_seq floor_seq: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO honcho_bindings(session,grant_token,endpoint,workspace,human,assistant,remote,cursor,start_seq,floor_seq) VALUES(@session,@token,@endpoint,@workspace,@human,@assistant,@remote,@cursor,@cursor,@floor_seq)",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(token),
      sqlight.text(endpoint),
      sqlight.text(workspace),
      sqlight.text(human),
      sqlight.text(assistant),
      sqlight.text(remote),
      sqlight.int(cursor),
      sqlight.int(floor_seq),
    ],
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/binding.sql
pub type BindingRow {
  BindingRow(
    session: String,
    grant_token: String,
    endpoint: String,
    workspace: String,
    human: String,
    assistant: String,
    remote: String,
    cursor: Int,
    start_seq: Int,
    floor_seq: Int,
    backfill_cursor: Int,
    revision: Int,
    blocked: String,
    last_delivery: Int,
    next_attempt: Int,
    failures: Int,
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/binding.sql
pub fn binding(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(BindingRow), String) {
  albedo_sqlite.rows(
    "SELECT * FROM honcho_bindings WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use session <- decode.field(0, decode.string)
      use grant_token <- decode.field(1, decode.string)
      use endpoint <- decode.field(2, decode.string)
      use workspace <- decode.field(3, decode.string)
      use human <- decode.field(4, decode.string)
      use assistant <- decode.field(5, decode.string)
      use remote <- decode.field(6, decode.string)
      use cursor <- decode.field(7, decode.int)
      use start_seq <- decode.field(8, decode.int)
      use floor_seq <- decode.field(9, decode.int)
      use backfill_cursor <- decode.field(10, decode.int)
      use revision <- decode.field(11, decode.int)
      use blocked <- decode.field(12, decode.string)
      use last_delivery <- decode.field(13, decode.int)
      use next_attempt <- decode.field(14, decode.int)
      use failures <- decode.field(15, decode.int)
      decode.success(BindingRow(
        session:,
        grant_token:,
        endpoint:,
        workspace:,
        human:,
        assistant:,
        remote:,
        cursor:,
        start_seq:,
        floor_seq:,
        backfill_cursor:,
        revision:,
        blocked:,
        last_delivery:,
        next_attempt:,
        failures:,
      ))
    },
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/block.sql
pub fn block(
  db db: sqlight.Connection,
  reason reason: String,
  session session: String,
  token token: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE honcho_bindings SET blocked=@reason,next_attempt=0 WHERE session=@session AND grant_token=@token",
    on: db,
    with: [sqlight.text(reason), sqlight.text(session), sqlight.text(token)],
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/boundary.sql
pub type BoundaryRow {
  BoundaryRow(session: String, floor_seq: Int, require_bind: Int)
}

/// Generated from src/albedo_ext_honcho/ledger/sql/boundary.sql
pub fn boundary(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(BoundaryRow), String) {
  albedo_sqlite.rows(
    "SELECT * FROM honcho_boundaries WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use session <- decode.field(0, decode.string)
      use floor_seq <- decode.field(1, decode.int)
      use require_bind <- decode.field(2, decode.int)
      decode.success(BoundaryRow(session:, floor_seq:, require_bind:))
    },
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/clear_outbox.sql
pub fn clear_outbox(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM honcho_outbox WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/count_pending.sql
pub fn count_pending(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT COUNT(*) AS pending FROM honcho_outbox WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/defer.sql
pub fn defer(
  db db: sqlight.Connection,
  at at: Int,
  session session: String,
  token token: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE honcho_bindings SET next_attempt=@at,failures=failures+1 WHERE session=@session AND grant_token=@token",
    on: db,
    with: [sqlight.int(at), sqlight.text(session), sqlight.text(token)],
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/enqueue.sql
pub fn enqueue(
  db db: sqlight.Connection,
  session session: String,
  seq seq: Int,
  part part: Int,
  peer peer: String,
  key key: String,
  content content: String,
  created created: Option(String),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO honcho_outbox(session,seq,part,peer,source_key,content,created) VALUES(@session,@seq,@part,@peer,@key,@content,@created)",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.int(seq),
      sqlight.int(part),
      sqlight.text(peer),
      sqlight.text(key),
      sqlight.text(content),
      sqlight.nullable(sqlight.text, created),
    ],
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/forget.sql
pub fn forget(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM honcho_bindings WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/forget_boundary.sql
pub fn forget_boundary(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM honcho_boundaries WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/initialise.sql
pub fn initialise(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_honcho/ledger/sql/initialise.sql",
      "CREATE TABLE IF NOT EXISTS honcho_bindings (\n  session TEXT NOT NULL PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE,\n  grant_token TEXT NOT NULL, endpoint TEXT NOT NULL, workspace TEXT NOT NULL,\n  human TEXT NOT NULL, assistant TEXT NOT NULL, remote TEXT NOT NULL,\n  cursor INTEGER NOT NULL, start_seq INTEGER NOT NULL, floor_seq INTEGER NOT NULL, backfill_cursor INTEGER NOT NULL DEFAULT -1,\n  revision INTEGER NOT NULL DEFAULT 0, blocked TEXT NOT NULL DEFAULT '', last_delivery INTEGER NOT NULL DEFAULT 0,\n  next_attempt INTEGER NOT NULL DEFAULT 0, failures INTEGER NOT NULL DEFAULT 0\n);\nCREATE TABLE IF NOT EXISTS honcho_outbox (\n  session TEXT NOT NULL REFERENCES honcho_bindings(session) ON DELETE CASCADE,\n  seq INTEGER NOT NULL, part INTEGER NOT NULL, peer TEXT NOT NULL,\n  source_key TEXT NOT NULL, content TEXT NOT NULL, created TEXT,\n  attempted INTEGER NOT NULL DEFAULT 0,\n  PRIMARY KEY(session,seq,part)\n);\nCREATE INDEX IF NOT EXISTS honcho_due ON honcho_bindings(next_attempt);\nCREATE TABLE IF NOT EXISTS honcho_boundaries (\n  session TEXT NOT NULL PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE,\n  floor_seq INTEGER NOT NULL, require_bind INTEGER NOT NULL\n);\n\nCREATE TABLE IF NOT EXISTS honcho_receipts (\n  session TEXT NOT NULL REFERENCES honcho_bindings(session) ON DELETE CASCADE,\n  seq INTEGER NOT NULL, part INTEGER NOT NULL, source_key TEXT NOT NULL, receipt TEXT NOT NULL,\n  PRIMARY KEY (session,seq,part)\n);",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/pending.sql
pub type PendingRow {
  PendingRow(
    session: String,
    seq: Int,
    part: Int,
    peer: String,
    source_key: String,
    content: String,
    created: Option(String),
    attempted: Int,
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/pending.sql
pub fn pending(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(PendingRow), String) {
  albedo_sqlite.rows(
    "SELECT * FROM honcho_outbox WHERE session=@session ORDER BY seq,part LIMIT 1",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use session <- decode.field(0, decode.string)
      use seq <- decode.field(1, decode.int)
      use part <- decode.field(2, decode.int)
      use peer <- decode.field(3, decode.string)
      use source_key <- decode.field(4, decode.string)
      use content <- decode.field(5, decode.string)
      use created <- decode.field(6, decode.optional(decode.string))
      use attempted <- decode.field(7, decode.int)
      decode.success(PendingRow(
        session:,
        seq:,
        part:,
        peer:,
        source_key:,
        content:,
        created:,
        attempted:,
      ))
    },
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/record_receipt.sql
pub fn record_receipt(
  db db: sqlight.Connection,
  session session: String,
  seq seq: Int,
  part part: Int,
  key key: String,
  receipt receipt: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO honcho_receipts(session,seq,part,source_key,receipt) VALUES(@session,@seq,@part,@key,@receipt)",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.int(seq),
      sqlight.int(part),
      sqlight.text(key),
      sqlight.text(receipt),
    ],
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/record_success.sql
pub fn record_success(
  db db: sqlight.Connection,
  now now: Int,
  session session: String,
  token token: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE honcho_bindings SET last_delivery=@now,next_attempt=0,failures=0,blocked='' WHERE session=@session AND grant_token=@token",
    on: db,
    with: [sqlight.int(now), sqlight.text(session), sqlight.text(token)],
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/regrant.sql
pub fn regrant(
  db db: sqlight.Connection,
  token token: String,
  cursor cursor: Int,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE honcho_bindings SET grant_token=@token,cursor=@cursor,start_seq=@cursor,floor_seq=@cursor,backfill_cursor=-1,revision=revision+1,blocked='',failures=0,next_attempt=0 WHERE session=@session",
    on: db,
    with: [sqlight.text(token), sqlight.int(cursor), sqlight.text(session)],
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/remove.sql
pub fn remove(
  db db: sqlight.Connection,
  session session: String,
  key key: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM honcho_outbox WHERE session=@session AND source_key=@key",
    on: db,
    with: [sqlight.text(session), sqlight.text(key)],
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/rewound.sql
pub fn rewound(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE honcho_bindings SET revision=revision+1 WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/sessions.sql
pub fn sessions(db db: sqlight.Connection) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT session FROM honcho_bindings ORDER BY session",
    on: db,
    with: [],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/set_boundary.sql
pub fn set_boundary(
  db db: sqlight.Connection,
  session session: String,
  floor_seq floor_seq: Int,
  require_bind require_bind: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO honcho_boundaries(session,floor_seq,require_bind) VALUES(@session,@floor_seq,@require_bind) ON CONFLICT(session) DO UPDATE SET floor_seq=excluded.floor_seq,require_bind=excluded.require_bind",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.int(floor_seq),
      sqlight.int(require_bind),
    ],
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/truncate_outbox.sql
pub fn truncate_outbox(
  db db: sqlight.Connection,
  session session: String,
  keep keep: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM honcho_outbox WHERE session=@session AND seq>@keep",
    on: db,
    with: [sqlight.text(session), sqlight.int(keep)],
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/unblock.sql
pub fn unblock(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE honcho_bindings SET blocked='',next_attempt=0,failures=0 WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/unconfirmed.sql
pub fn unconfirmed(
  db db: sqlight.Connection,
  reason reason: String,
  at at: Int,
  session session: String,
  token token: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE honcho_bindings SET blocked=@reason,next_attempt=@at WHERE session=@session AND grant_token=@token",
    on: db,
    with: [
      sqlight.text(reason),
      sqlight.int(at),
      sqlight.text(session),
      sqlight.text(token),
    ],
  )
}
