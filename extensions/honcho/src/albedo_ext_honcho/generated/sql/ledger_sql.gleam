import albedo_sqlite
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo_ext_honcho/ledger/sql/add_copy_columns.sql
pub fn add_copy_columns(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo_ext_honcho/ledger/sql/add_copy_columns.sql",
      #("honcho_outbox", [
        #(
          "copy_remote",
          "ALTER TABLE honcho_outbox ADD COLUMN copy_remote TEXT NOT NULL DEFAULT '';",
        ),
        #(
          "copy_source",
          "ALTER TABLE honcho_outbox ADD COLUMN copy_source TEXT NOT NULL DEFAULT '';",
        ),
        #(
          "copy_receipt",
          "ALTER TABLE honcho_outbox ADD COLUMN copy_receipt TEXT NOT NULL DEFAULT '';",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo_ext_honcho/ledger/sql/add_fork.sql
pub fn add_fork(
  db db: sqlight.Connection,
  session session: String,
  cutoff cutoff: Int,
  parent parent: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO honcho_forks(session,parent,parent_remote,parent_grant,parent_revision,cutoff) SELECT @session,session,remote,grant_token,revision,@cutoff FROM honcho_bindings WHERE session=@parent",
    on: db,
    with: [sqlight.text(session), sqlight.int(cutoff), sqlight.text(parent)],
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/add_run.sql
pub fn add_run(
  db db: sqlight.Connection,
  session session: String,
  first_seq first_seq: Int,
  last_seq last_seq: Int,
  delta delta: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO honcho_fork_runs(session,first_seq,last_seq,delta) VALUES(@session,@first_seq,@last_seq,@delta)",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.int(first_seq),
      sqlight.int(last_seq),
      sqlight.int(delta),
    ],
  )
}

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
    clone_requested: Int,
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/binding.sql
pub fn binding(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(BindingRow), String) {
  albedo_sqlite.rows(
    "SELECT b.*, EXISTS(SELECT 1 FROM honcho_forks f WHERE f.session=b.session AND f.state='requested') AS clone_requested FROM honcho_bindings b WHERE b.session=@session",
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
      use clone_requested <- decode.field(16, decode.int)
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
        clone_requested:,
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

/// Generated from src/albedo_ext_honcho/ledger/sql/cancel_copy.sql
pub fn cancel_copy(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM honcho_outbox WHERE session=@session AND copy_remote<>''",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/cancel_fork.sql
pub fn cancel_fork(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE honcho_forks SET state='cancelled' WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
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

/// Generated from src/albedo_ext_honcho/ledger/sql/cut_fork.sql
pub fn cut_fork(
  db db: sqlight.Connection,
  session session: String,
  keep keep: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM honcho_fork_runs WHERE session=@session AND first_seq+delta>@keep",
    on: db,
    with: [sqlight.text(session), sqlight.int(keep)],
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

/// Generated from src/albedo_ext_honcho/ledger/sql/finish_clone.sql
pub fn finish_clone(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE honcho_forks SET state='queued' WHERE session=@session AND state='requested'",
    on: db,
    with: [sqlight.text(session)],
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

/// Generated from src/albedo_ext_honcho/ledger/sql/forget_fork.sql
pub fn forget_fork(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM honcho_forks WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/fork.sql
pub type ForkRow {
  ForkRow(
    session: String,
    parent: String,
    parent_remote: String,
    parent_grant: String,
    parent_revision: Int,
    cutoff: Int,
    state: String,
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/fork.sql
pub fn fork(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(ForkRow), String) {
  albedo_sqlite.rows(
    "SELECT * FROM honcho_forks WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use session <- decode.field(0, decode.string)
      use parent <- decode.field(1, decode.string)
      use parent_remote <- decode.field(2, decode.string)
      use parent_grant <- decode.field(3, decode.string)
      use parent_revision <- decode.field(4, decode.int)
      use cutoff <- decode.field(5, decode.int)
      use state <- decode.field(6, decode.string)
      decode.success(ForkRow(
        session:,
        parent:,
        parent_remote:,
        parent_grant:,
        parent_revision:,
        cutoff:,
        state:,
      ))
    },
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/fork_status.sql
pub fn fork_status(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT CASE WHEN state='queued' AND NOT EXISTS(SELECT 1 FROM honcho_outbox WHERE session=@session AND copy_remote<>'') THEN 'complete' ELSE state END AS status FROM honcho_forks WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/has_sent.sql
pub fn has_sent(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT EXISTS(SELECT 1 FROM honcho_receipts WHERE session=@session UNION ALL SELECT 1 FROM honcho_outbox WHERE session=@session AND attempted=1) AS has_sent",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/initialise.sql
pub fn initialise(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_honcho/ledger/sql/initialise.sql",
      "CREATE TABLE IF NOT EXISTS honcho_bindings (\n  session TEXT NOT NULL PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE,\n  grant_token TEXT NOT NULL, endpoint TEXT NOT NULL, workspace TEXT NOT NULL,\n  human TEXT NOT NULL, assistant TEXT NOT NULL, remote TEXT NOT NULL,\n  cursor INTEGER NOT NULL, start_seq INTEGER NOT NULL, floor_seq INTEGER NOT NULL, backfill_cursor INTEGER NOT NULL DEFAULT -1,\n  revision INTEGER NOT NULL DEFAULT 0, blocked TEXT NOT NULL DEFAULT '', last_delivery INTEGER NOT NULL DEFAULT 0,\n  next_attempt INTEGER NOT NULL DEFAULT 0, failures INTEGER NOT NULL DEFAULT 0\n);\nCREATE TABLE IF NOT EXISTS honcho_outbox (\n  session TEXT NOT NULL REFERENCES honcho_bindings(session) ON DELETE CASCADE,\n  seq INTEGER NOT NULL, part INTEGER NOT NULL, peer TEXT NOT NULL,\n  source_key TEXT NOT NULL, content TEXT NOT NULL, created TEXT,\n  attempted INTEGER NOT NULL DEFAULT 0,\n  copy_remote TEXT NOT NULL DEFAULT '', copy_source TEXT NOT NULL DEFAULT '', copy_receipt TEXT NOT NULL DEFAULT '',\n  PRIMARY KEY(session,seq,part)\n);\nCREATE INDEX IF NOT EXISTS honcho_due ON honcho_bindings(next_attempt);\nCREATE TABLE IF NOT EXISTS honcho_boundaries (\n  session TEXT NOT NULL PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE,\n  floor_seq INTEGER NOT NULL, require_bind INTEGER NOT NULL\n);\n\nCREATE TABLE IF NOT EXISTS honcho_receipts (\n  session TEXT NOT NULL REFERENCES honcho_bindings(session) ON DELETE CASCADE,\n  seq INTEGER NOT NULL, part INTEGER NOT NULL, source_key TEXT NOT NULL, receipt TEXT NOT NULL,\n  PRIMARY KEY (session,seq,part)\n);\nCREATE TABLE IF NOT EXISTS honcho_forks (\n  session TEXT NOT NULL PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE,\n  parent TEXT NOT NULL, parent_remote TEXT NOT NULL, parent_grant TEXT NOT NULL,\n  parent_revision INTEGER NOT NULL, cutoff INTEGER NOT NULL, state TEXT NOT NULL DEFAULT 'available'\n);\nCREATE TABLE IF NOT EXISTS honcho_fork_runs (\n  session TEXT NOT NULL REFERENCES honcho_forks(session) ON DELETE CASCADE,\n  first_seq INTEGER NOT NULL, last_seq INTEGER NOT NULL, delta INTEGER NOT NULL,\n  PRIMARY KEY (session,first_seq)\n);\nCREATE TABLE IF NOT EXISTS honcho_discord_jobs (\n  id INTEGER PRIMARY KEY AUTOINCREMENT,\n  session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n  bot TEXT NOT NULL, epoch TEXT NOT NULL, channel TEXT NOT NULL, author TEXT NOT NULL, message TEXT NOT NULL,\n  grant_token TEXT NOT NULL, target TEXT NOT NULL, content TEXT NOT NULL,\n  recall INTEGER NOT NULL, created TEXT,\n  attempted INTEGER NOT NULL DEFAULT 0,\n  next_attempt INTEGER NOT NULL DEFAULT 0, failures INTEGER NOT NULL DEFAULT 0,\n  UNIQUE(bot,channel,message)\n);\nCREATE INDEX IF NOT EXISTS honcho_discord_pending ON honcho_discord_jobs(session,id);\nCREATE INDEX IF NOT EXISTS honcho_discord_due ON honcho_discord_jobs(session,next_attempt,id);\nCREATE TABLE IF NOT EXISTS honcho_owner_epochs (\n  session TEXT NOT NULL PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE,\n  epoch TEXT NOT NULL\n);",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/parent_pending.sql
pub fn parent_pending(
  db db: sqlight.Connection,
  session session: String,
  cutoff cutoff: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT EXISTS(SELECT 1 FROM honcho_outbox WHERE session=@session AND seq<=@cutoff) AS pending",
    on: db,
    with: [sqlight.text(session), sqlight.int(cutoff)],
    expecting: decode.field(0, decode.int, decode.success),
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
    copy_remote: String,
    copy_source: String,
    copy_receipt: String,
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
      use copy_remote <- decode.field(8, decode.string)
      use copy_source <- decode.field(9, decode.string)
      use copy_receipt <- decode.field(10, decode.string)
      decode.success(PendingRow(
        session:,
        seq:,
        part:,
        peer:,
        source_key:,
        content:,
        created:,
        attempted:,
        copy_remote:,
        copy_source:,
        copy_receipt:,
      ))
    },
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/queue_clone.sql
pub fn queue_clone(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO honcho_outbox(session,seq,part,peer,source_key,content,copy_remote,copy_source,copy_receipt) SELECT f.session, r.seq+m.delta, r.part,'', b.remote || '-' || (r.seq+m.delta) || '-' || r.part,'',f.parent_remote,r.source_key,r.receipt FROM honcho_forks f JOIN honcho_bindings b ON b.session=f.session JOIN honcho_fork_runs m ON m.session=f.session JOIN honcho_receipts r ON r.session=f.parent AND r.seq BETWEEN m.first_seq AND m.last_seq WHERE f.session=@session AND f.state='requested'",
    on: db,
    with: [sqlight.text(session)],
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

/// Generated from src/albedo_ext_honcho/ledger/sql/release_counts.sql
pub type ReleaseCountsRow {
  ReleaseCountsRow(
    outbox_parts: Int,
    attempted_outbox_parts: Int,
    discord_jobs: Int,
    attempted_discord_jobs: Int,
    clone_requests: Int,
    backfill_bindings: Int,
    blocked_bindings: Int,
    retry_bindings: Int,
    retry_discord_jobs: Int,
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/release_counts.sql
pub fn release_counts(
  db db: sqlight.Connection,
  now now: Int,
) -> Result(List(ReleaseCountsRow), String) {
  albedo_sqlite.rows(
    "SELECT (SELECT COUNT(*) FROM honcho_outbox) AS outbox_parts, (SELECT COUNT(*) FROM honcho_outbox WHERE attempted != 0) AS attempted_outbox_parts, (SELECT COUNT(*) FROM honcho_discord_jobs) AS discord_jobs, (SELECT COUNT(*) FROM honcho_discord_jobs WHERE attempted != 0) AS attempted_discord_jobs, (SELECT COUNT(*) FROM honcho_forks WHERE state='requested') AS clone_requests, (SELECT COUNT(*) FROM honcho_bindings WHERE backfill_cursor >= 0 AND backfill_cursor < start_seq) AS backfill_bindings, (SELECT COUNT(*) FROM honcho_bindings WHERE blocked != '') AS blocked_bindings, (SELECT COUNT(*) FROM honcho_bindings WHERE next_attempt > @now) AS retry_bindings, (SELECT COUNT(*) FROM honcho_discord_jobs WHERE next_attempt > @now) AS retry_discord_jobs",
    on: db,
    with: [sqlight.int(now)],
    expecting: {
      use outbox_parts <- decode.field(0, decode.int)
      use attempted_outbox_parts <- decode.field(1, decode.int)
      use discord_jobs <- decode.field(2, decode.int)
      use attempted_discord_jobs <- decode.field(3, decode.int)
      use clone_requests <- decode.field(4, decode.int)
      use backfill_bindings <- decode.field(5, decode.int)
      use blocked_bindings <- decode.field(6, decode.int)
      use retry_bindings <- decode.field(7, decode.int)
      use retry_discord_jobs <- decode.field(8, decode.int)
      decode.success(ReleaseCountsRow(
        outbox_parts:,
        attempted_outbox_parts:,
        discord_jobs:,
        attempted_discord_jobs:,
        clone_requests:,
        backfill_bindings:,
        blocked_bindings:,
        retry_bindings:,
        retry_discord_jobs:,
      ))
    },
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/release_cursors.sql
pub type ReleaseCursorsRow {
  ReleaseCursorsRow(
    session: String,
    cursor: Int,
    start_seq: Int,
    backfill_cursor: Int,
  )
}

/// Generated from src/albedo_ext_honcho/ledger/sql/release_cursors.sql
pub fn release_cursors(
  db db: sqlight.Connection,
) -> Result(List(ReleaseCursorsRow), String) {
  albedo_sqlite.rows(
    "SELECT session,cursor,start_seq,backfill_cursor FROM honcho_bindings ORDER BY session",
    on: db,
    with: [],
    expecting: {
      use session <- decode.field(0, decode.string)
      use cursor <- decode.field(1, decode.int)
      use start_seq <- decode.field(2, decode.int)
      use backfill_cursor <- decode.field(3, decode.int)
      decode.success(ReleaseCursorsRow(
        session:,
        cursor:,
        start_seq:,
        backfill_cursor:,
      ))
    },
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

/// Generated from src/albedo_ext_honcho/ledger/sql/request_clone.sql
pub fn request_clone(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE honcho_forks SET state='requested' WHERE session=@session AND state='available'",
    on: db,
    with: [sqlight.text(session)],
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

/// Generated from src/albedo_ext_honcho/ledger/sql/trim_fork.sql
pub fn trim_fork(
  db db: sqlight.Connection,
  keep keep: Int,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE honcho_fork_runs SET last_seq=@keep-delta WHERE session=@session AND last_seq+delta>@keep",
    on: db,
    with: [sqlight.int(keep), sqlight.text(session)],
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
