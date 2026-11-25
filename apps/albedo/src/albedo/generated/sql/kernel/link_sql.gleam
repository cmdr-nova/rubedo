import albedo_sqlite
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/kernel/link/sql/all.sql
///   src/albedo/kernel/link/sql/lookup.sql
///   src/albedo/kernel/link/sql/staged.sql
///   src/albedo/kernel/link/sql/stages.sql
pub type KernelRow {
  KernelRow(
    session: String,
    kernel: String,
    token: String,
    run_dir: String,
    cwd: String,
    modules: String,
    out_seq: Int,
    owned: String,
  )
}

fn kernel_row_decoder() -> decode.Decoder(KernelRow) {
  use session <- decode.field(0, decode.string)
  use kernel <- decode.field(1, decode.string)
  use token <- decode.field(2, decode.string)
  use run_dir <- decode.field(3, decode.string)
  use cwd <- decode.field(4, decode.string)
  use modules <- decode.field(5, decode.string)
  use out_seq <- decode.field(6, decode.int)
  use owned <- decode.field(7, decode.string)
  decode.success(KernelRow(
    session:,
    kernel:,
    token:,
    run_dir:,
    cwd:,
    modules:,
    out_seq:,
    owned:,
  ))
}

/// Generated from src/albedo/kernel/link/sql/add_kernel_stages_home.sql
pub fn add_kernel_stages_home(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo/kernel/link/sql/add_kernel_stages_home.sql",
      #("kernel_stages", [
        #("home", "ALTER TABLE kernel_stages ADD COLUMN home TEXT;"),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo/kernel/link/sql/all.sql
pub fn all(db db: sqlight.Connection) -> Result(List(KernelRow), String) {
  albedo_sqlite.rows(
    "SELECT session AS session, kernel, token, run_dir, cwd, modules, out_seq, CAST(json_object('pid',pid,'pgid',pgid,'leader',leader,'groups',json(groups)) AS TEXT) AS owned FROM kernel_links ORDER BY rowid",
    on: db,
    with: [],
    expecting: kernel_row_decoder(),
  )
}

/// Generated from src/albedo/kernel/link/sql/announce_orphans.sql
pub fn announce_orphans(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE kernel_orphans SET announced=1 WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/kernel/link/sql/call.sql
pub fn call(
  db db: sqlight.Connection,
  kernel kernel: String,
  call call: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "INSERT INTO kernel_calls(kernel,call) VALUES(?,?) ON CONFLICT DO NOTHING RETURNING call AS call",
    on: db,
    with: [sqlight.text(kernel), sqlight.text(call)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/kernel/link/sql/call_reply_state.sql
pub type CallReplyStateRow {
  CallReplyStateRow(reply_seq: Option(Int), kept: Int)
}

/// Generated from src/albedo/kernel/link/sql/call_reply_state.sql
pub fn call_reply_state(
  db db: sqlight.Connection,
  session session: String,
  kernel kernel: String,
  call call: String,
) -> Result(List(CallReplyStateRow), String) {
  albedo_sqlite.rows(
    "SELECT reply_seq, CAST(EXISTS(SELECT 1 FROM kernel_outbox o WHERE o.session=@session AND o.kernel=c.kernel AND o.seq=c.reply_seq) AS INTEGER) AS kept FROM kernel_calls c WHERE c.kernel=@kernel AND c.call=@call",
    on: db,
    with: [sqlight.text(session), sqlight.text(kernel), sqlight.text(call)],
    expecting: {
      use reply_seq <- decode.field(0, decode.optional(decode.int))
      use kept <- decode.field(1, decode.int)
      decode.success(CallReplyStateRow(reply_seq:, kept:))
    },
  )
}

/// Generated from src/albedo/kernel/link/sql/count_sent.sql
pub fn count_sent(
  db db: sqlight.Connection,
  seq seq: Int,
  kernel kernel: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE kernel_records SET out_seq = max(out_seq, @seq) WHERE kernel = @kernel",
    on: db,
    with: [sqlight.int(seq), sqlight.text(kernel)],
  )
}

/// Generated from src/albedo/kernel/link/sql/create_link.sql
pub fn create_link(
  db db: sqlight.Connection,
  session session: Option(String),
  kernel kernel: String,
  token token: String,
  run_dir run_dir: String,
  cwd cwd: String,
  modules modules: String,
  home home: Option(String),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO kernel_links(session,kernel,token,run_dir,cwd,modules,home) VALUES(@session,@kernel,@token,@run_dir,@cwd,@modules,@home)",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, session),
      sqlight.text(kernel),
      sqlight.text(token),
      sqlight.text(run_dir),
      sqlight.text(cwd),
      sqlight.text(modules),
      sqlight.nullable(sqlight.text, home),
    ],
  )
}

/// Generated from src/albedo/kernel/link/sql/create_link_tables.sql
pub fn create_link_tables(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/kernel/link/sql/create_link_tables.sql",
      "CREATE TABLE IF NOT EXISTS kernel_links (\n      session TEXT PRIMARY KEY, kernel TEXT NOT NULL UNIQUE, token TEXT NOT NULL,\n      run_dir TEXT NOT NULL, cwd TEXT NOT NULL, modules TEXT NOT NULL,\n      pid INTEGER, pgid INTEGER, leader TEXT, epoch INTEGER NOT NULL DEFAULT 0,\n      out_seq INTEGER NOT NULL DEFAULT 0, groups TEXT NOT NULL DEFAULT '{}',\n      created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')));\n    CREATE TABLE IF NOT EXISTS kernel_outbox (\n      session TEXT NOT NULL, kernel TEXT NOT NULL, seq INTEGER NOT NULL,\n      frame BLOB NOT NULL, PRIMARY KEY (session, kernel, seq));\n    CREATE TABLE IF NOT EXISTS kernel_calls (\n      kernel TEXT NOT NULL, call TEXT NOT NULL, reply_seq INTEGER,\n      PRIMARY KEY (kernel, call));\n    CREATE INDEX IF NOT EXISTS kernel_calls_reply\n      ON kernel_calls (kernel, reply_seq) WHERE reply_seq IS NOT NULL;\n    CREATE TABLE IF NOT EXISTS kernel_lost (\n      session TEXT PRIMARY KEY, jobs TEXT NOT NULL);\n    CREATE TABLE IF NOT EXISTS kernel_orphans (\n      kernel TEXT PRIMARY KEY, session TEXT NOT NULL, run_dir TEXT NOT NULL,\n      cwd TEXT NOT NULL, pid INTEGER, pgid INTEGER, leader TEXT,\n      groups TEXT NOT NULL DEFAULT '{}', home TEXT, orphaned_at INTEGER NOT NULL,\n      announced INTEGER NOT NULL DEFAULT 0);",
    ),
    on: db,
  )
}

/// Generated from src/albedo/kernel/link/sql/create_stage.sql
pub fn create_stage(
  db db: sqlight.Connection,
  session session: Option(String),
  kernel kernel: String,
  token token: String,
  run_dir run_dir: String,
  cwd cwd: String,
  modules modules: String,
  home home: Option(String),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO kernel_stages(session,kernel,token,run_dir,cwd,modules,home) VALUES(@session,@kernel,@token,@run_dir,@cwd,@modules,@home)",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, session),
      sqlight.text(kernel),
      sqlight.text(token),
      sqlight.text(run_dir),
      sqlight.text(cwd),
      sqlight.text(modules),
      sqlight.nullable(sqlight.text, home),
    ],
  )
}

/// Generated from src/albedo/kernel/link/sql/create_stages.sql
pub fn create_stages(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/kernel/link/sql/create_stages.sql",
      "CREATE TABLE IF NOT EXISTS kernel_stages (\n      session TEXT PRIMARY KEY, kernel TEXT NOT NULL UNIQUE, token TEXT NOT NULL,\n      run_dir TEXT NOT NULL, cwd TEXT NOT NULL, modules TEXT NOT NULL,\n      pid INTEGER, pgid INTEGER, leader TEXT, epoch INTEGER NOT NULL DEFAULT 0,\n      out_seq INTEGER NOT NULL DEFAULT 0, groups TEXT NOT NULL DEFAULT '{}',\n      ready INTEGER NOT NULL DEFAULT 0);",
    ),
    on: db,
  )
}

/// Generated from src/albedo/kernel/link/sql/delete_acknowledged_calls.sql
pub fn delete_acknowledged_calls(
  db db: sqlight.Connection,
  kernel kernel: String,
  reply_seq reply_seq: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM kernel_calls WHERE kernel=? AND reply_seq<=?",
    on: db,
    with: [sqlight.text(kernel), sqlight.int(reply_seq)],
  )
}

/// Generated from src/albedo/kernel/link/sql/delete_foreign_orphans.sql
pub fn delete_foreign_orphans(
  db db: sqlight.Connection,
  param param: String,
  home home: Option(String),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM kernel_orphans WHERE CASE WHEN home IS NULL THEN substr(run_dir, 1, length(?1)) <> ?1 ELSE home <> ?2 END",
    on: db,
    with: [sqlight.text(param), sqlight.nullable(sqlight.text, home)],
  )
}

/// Generated from src/albedo/kernel/link/sql/delete_kernel_link.sql
pub fn delete_kernel_link(
  db db: sqlight.Connection,
  session session: String,
  kernel kernel: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM kernel_links WHERE session=@session AND kernel=@kernel",
    on: db,
    with: [sqlight.text(session), sqlight.text(kernel)],
  )
}

/// Generated from src/albedo/kernel/link/sql/delete_kernel_outbox.sql
pub fn delete_kernel_outbox(
  db db: sqlight.Connection,
  session session: String,
  kernel kernel: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM kernel_outbox WHERE session=@session AND kernel=@kernel",
    on: db,
    with: [sqlight.text(session), sqlight.text(kernel)],
  )
}

/// Generated from src/albedo/kernel/link/sql/delete_live_calls.sql
pub fn delete_live_calls(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM kernel_calls WHERE kernel IN (SELECT kernel FROM kernel_links WHERE session=@session)",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/kernel/link/sql/delete_published_stage.sql
pub fn delete_published_stage(
  db db: sqlight.Connection,
  session session: String,
  kernel kernel: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM kernel_stages WHERE session=? AND kernel=?",
    on: db,
    with: [sqlight.text(session), sqlight.text(kernel)],
  )
}

/// Generated from src/albedo/kernel/link/sql/delete_session_link.sql
pub fn delete_session_link(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM kernel_links WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/kernel/link/sql/delete_session_outbox.sql
pub fn delete_session_outbox(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM kernel_outbox WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/kernel/link/sql/delete_session_stage.sql
pub fn delete_session_stage(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM kernel_stages WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/kernel/link/sql/delete_staged_calls.sql
pub fn delete_staged_calls(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM kernel_calls WHERE kernel IN (SELECT kernel FROM kernel_stages WHERE session=@session)",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/kernel/link/sql/disown.sql
pub type DisownRow {
  DisownRow(session: String, kernel: String)
}

/// Generated from src/albedo/kernel/link/sql/disown.sql
pub fn disown(
  db db: sqlight.Connection,
  param param: String,
  home home: Option(String),
) -> Result(List(DisownRow), String) {
  albedo_sqlite.rows(
    "SELECT session AS session, kernel AS kernel FROM (SELECT session,kernel,run_dir,home FROM kernel_links UNION ALL SELECT session,kernel,run_dir,home FROM kernel_stages) WHERE CASE WHEN home IS NULL THEN instr(run_dir, '/.albedo-remote/run/') = 0 AND substr(run_dir, 1, length(?1)) <> ?1 ELSE home <> ?2 END",
    on: db,
    with: [sqlight.text(param), sqlight.nullable(sqlight.text, home)],
    expecting: {
      use session <- decode.field(0, decode.string)
      use kernel <- decode.field(1, decode.string)
      decode.success(DisownRow(session:, kernel:))
    },
  )
}

/// Generated from src/albedo/kernel/link/sql/ensure.sql
pub fn ensure(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT 1 AS value FROM sqlite_master WHERE type='view' AND name='kernel_records'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/kernel/link/sql/forget_acked.sql
pub fn forget_acked(
  db db: sqlight.Connection,
  session session: String,
  kernel kernel: String,
  seq seq: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM kernel_outbox WHERE session=? AND kernel=? AND seq<=?",
    on: db,
    with: [sqlight.text(session), sqlight.text(kernel), sqlight.int(seq)],
  )
}

/// Generated from src/albedo/kernel/link/sql/forget_kernel.sql
pub fn forget_kernel(
  db db: sqlight.Connection,
  kernel kernel: String,
) -> Result(Nil, String) {
  albedo_sqlite.run("DELETE FROM kernel_calls WHERE kernel=?", on: db, with: [
    sqlight.text(kernel),
  ])
}

/// Generated from src/albedo/kernel/link/sql/forget_lost.sql
pub fn forget_lost(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run("DELETE FROM kernel_lost WHERE session=?", on: db, with: [
    sqlight.text(session),
  ])
}

/// Generated from src/albedo/kernel/link/sql/forget_orphan.sql
pub fn forget_orphan(
  db db: sqlight.Connection,
  kernel kernel: String,
) -> Result(Nil, String) {
  albedo_sqlite.run("DELETE FROM kernel_orphans WHERE kernel=?", on: db, with: [
    sqlight.text(kernel),
  ])
}

/// Generated from src/albedo/kernel/link/sql/identify.sql
pub fn identify(
  db db: sqlight.Connection,
  pid pid: Option(Int),
  pgid pgid: Option(Int),
  leader leader: Option(String),
  epoch epoch: Int,
  kernel kernel: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE kernel_records SET pid = @pid, pgid = @pgid, leader = @leader, epoch = @epoch WHERE kernel = @kernel",
    on: db,
    with: [
      sqlight.nullable(sqlight.int, pid),
      sqlight.nullable(sqlight.int, pgid),
      sqlight.nullable(sqlight.text, leader),
      sqlight.int(epoch),
      sqlight.text(kernel),
    ],
  )
}

/// Generated from src/albedo/kernel/link/sql/insert_outbox.sql
pub fn insert_outbox(
  db db: sqlight.Connection,
  session session: String,
  kernel kernel: String,
  seq seq: Int,
  frame frame: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR REPLACE INTO kernel_outbox(session, kernel, seq, frame) SELECT @session, @kernel, @seq, @frame WHERE EXISTS ( SELECT 1 FROM kernel_records WHERE session = @session AND kernel = @kernel )",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(kernel),
      sqlight.int(seq),
      sqlight.text(frame),
    ],
  )
}

/// Generated from src/albedo/kernel/link/sql/install_kernel_records.sql
pub fn install_kernel_records(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/kernel/link/sql/install_kernel_records.sql",
      "CREATE VIEW IF NOT EXISTS kernel_records AS\n      SELECT session,kernel,token,run_dir,cwd,modules,pid,pgid,leader,epoch,out_seq,groups FROM kernel_links\n      UNION ALL\n      SELECT session,kernel,token,run_dir,cwd,modules,pid,pgid,leader,epoch,out_seq,groups FROM kernel_stages;\n    CREATE TRIGGER IF NOT EXISTS kernel_records_update INSTEAD OF UPDATE ON kernel_records BEGIN\n      UPDATE kernel_links SET pid=NEW.pid,pgid=NEW.pgid,leader=NEW.leader,epoch=NEW.epoch,out_seq=NEW.out_seq,groups=NEW.groups WHERE kernel=OLD.kernel;\n      UPDATE kernel_stages SET pid=NEW.pid,pgid=NEW.pgid,leader=NEW.leader,epoch=NEW.epoch,out_seq=NEW.out_seq,groups=NEW.groups WHERE kernel=OLD.kernel;\n    END;\n    INSERT OR IGNORE INTO kernel_links(session,kernel,token,run_dir,cwd,modules,pid,pgid,leader,epoch,out_seq,groups,home)\n      SELECT session,kernel,token,run_dir,cwd,modules,pid,pgid,leader,epoch,out_seq,groups,home FROM kernel_stages\n      WHERE ready=1 AND NOT EXISTS(SELECT 1 FROM kernel_links WHERE kernel_links.session=kernel_stages.session);\n    DELETE FROM kernel_stages WHERE EXISTS(SELECT 1 FROM kernel_links WHERE kernel_links.kernel=kernel_stages.kernel);",
    ),
    on: db,
  )
}

/// Generated from src/albedo/kernel/link/sql/lookup.sql
pub fn lookup(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(KernelRow), String) {
  albedo_sqlite.rows(
    "SELECT session AS session, kernel, token, run_dir, cwd, modules, out_seq, CAST(json_object('pid',pid,'pgid',pgid,'leader',leader,'groups',json(groups)) AS TEXT) AS owned FROM kernel_links WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
    expecting: kernel_row_decoder(),
  )
}

/// Generated from src/albedo/kernel/link/sql/lose_with_reason.sql
pub fn lose_with_reason(
  db db: sqlight.Connection,
  session session: Option(String),
  jobs jobs: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR REPLACE INTO kernel_lost(session,jobs) VALUES(?,?)",
    on: db,
    with: [sqlight.nullable(sqlight.text, session), sqlight.text(jobs)],
  )
}

/// Generated from src/albedo/kernel/link/sql/lost_with_reason.sql
pub fn lost_with_reason(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT jobs FROM kernel_lost WHERE session=?",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/kernel/link/sql/orphaned.sql
pub fn orphaned(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT CAST(json_object('pid',pid,'pgid',pgid,'leader',leader,'groups',json(groups)) AS TEXT) AS owned FROM kernel_orphans WHERE session=@session AND announced=0",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/kernel/link/sql/orphans.sql
pub type OrphansRow {
  OrphansRow(
    session: String,
    kernel: String,
    run_dir: String,
    cwd: String,
    owned: String,
    orphaned_at: Int,
  )
}

/// Generated from src/albedo/kernel/link/sql/orphans.sql
pub fn orphans(db db: sqlight.Connection) -> Result(List(OrphansRow), String) {
  albedo_sqlite.rows(
    "SELECT session, kernel AS kernel, run_dir, cwd, CAST(json_object('pid',pid,'pgid',pgid,'leader',leader,'groups',json(groups)) AS TEXT) AS owned , orphaned_at FROM kernel_orphans ORDER BY orphaned_at DESC, rowid DESC",
    on: db,
    with: [],
    expecting: {
      use session <- decode.field(0, decode.string)
      use kernel <- decode.field(1, decode.string)
      use run_dir <- decode.field(2, decode.string)
      use cwd <- decode.field(3, decode.string)
      use owned <- decode.field(4, decode.string)
      use orphaned_at <- decode.field(5, decode.int)
      decode.success(OrphansRow(
        session:,
        kernel:,
        run_dir:,
        cwd:,
        owned:,
        orphaned_at:,
      ))
    },
  )
}

/// Generated from src/albedo/kernel/link/sql/own.sql
pub fn own(
  db db: sqlight.Connection,
  groups groups: String,
  kernel kernel: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE kernel_records SET groups=? WHERE kernel=?",
    on: db,
    with: [sqlight.text(groups), sqlight.text(kernel)],
  )
}

/// Generated from src/albedo/kernel/link/sql/pending.sql
pub type PendingRow {
  PendingRow(seq: Int, cast: String)
}

/// Generated from src/albedo/kernel/link/sql/pending.sql
pub fn pending(
  db db: sqlight.Connection,
  session session: String,
  kernel kernel: String,
) -> Result(List(PendingRow), String) {
  albedo_sqlite.rows(
    "SELECT seq,CAST(frame AS TEXT) FROM kernel_outbox WHERE session=? AND kernel=? ORDER BY seq",
    on: db,
    with: [sqlight.text(session), sqlight.text(kernel)],
    expecting: {
      use seq <- decode.field(0, decode.int)
      use cast <- decode.field(1, decode.string)
      decode.success(PendingRow(seq:, cast:))
    },
  )
}

/// Generated from src/albedo/kernel/link/sql/publish.sql
pub fn publish(
  db db: sqlight.Connection,
  session session: String,
  kernel kernel: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO kernel_links(session,kernel,token,run_dir,cwd,modules,pid,pgid,leader,epoch,out_seq,groups,home) SELECT session,kernel,token,run_dir,cwd,modules,pid,pgid,leader,epoch,out_seq,groups,home FROM kernel_stages WHERE session=? AND kernel=? AND ready=1",
    on: db,
    with: [sqlight.text(session), sqlight.text(kernel)],
  )
}

/// Generated from src/albedo/kernel/link/sql/published_kernel.sql
pub fn published_kernel(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT kernel FROM kernel_links WHERE session=?",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/kernel/link/sql/ready.sql
pub fn ready(
  db db: sqlight.Connection,
  session session: String,
  kernel kernel: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE kernel_stages SET ready=1 WHERE session=? AND kernel=?",
    on: db,
    with: [sqlight.text(session), sqlight.text(kernel)],
  )
}

/// Generated from src/albedo/kernel/link/sql/reconcile.sql
pub fn reconcile(db db: sqlight.Connection) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT run_dir FROM kernel_links UNION SELECT run_dir FROM kernel_stages UNION SELECT run_dir FROM kernel_orphans",
    on: db,
    with: [],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/kernel/link/sql/record_orphan.sql
pub fn record_orphan(
  db db: sqlight.Connection,
  orphaned_at orphaned_at: Int,
  session session: String,
  kernel kernel: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO kernel_orphans(kernel,session,run_dir,cwd,pid,pgid,leader,groups,home,orphaned_at) SELECT kernel,session,run_dir,cwd,pid,pgid,leader,groups,home,? FROM kernel_links WHERE session=? AND kernel=?",
    on: db,
    with: [
      sqlight.int(orphaned_at),
      sqlight.text(session),
      sqlight.text(kernel),
    ],
  )
}

/// Generated from src/albedo/kernel/link/sql/recover_orphan.sql
pub fn recover_orphan(
  db db: sqlight.Connection,
  kernel kernel: String,
  session session: String,
  run_dir run_dir: String,
  cwd cwd: String,
  owned owned: String,
  home home: String,
  orphaned_at orphaned_at: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO kernel_orphans( kernel, session, run_dir, cwd, pid, pgid, leader, groups, home, orphaned_at, announced ) SELECT @kernel, @session, @run_dir, @cwd, json_extract(@owned, '$.pid'), json_extract(@owned, '$.pgid'), json_extract(@owned, '$.leader'), json_extract(@owned, '$.groups'), @home, @orphaned_at, 1 WHERE NOT EXISTS (SELECT 1 FROM kernel_links WHERE run_dir = @run_dir) AND NOT EXISTS (SELECT 1 FROM kernel_stages WHERE run_dir = @run_dir) AND NOT EXISTS (SELECT 1 FROM kernel_orphans WHERE run_dir = @run_dir)",
    on: db,
    with: [
      sqlight.text(kernel),
      sqlight.text(session),
      sqlight.text(run_dir),
      sqlight.text(cwd),
      sqlight.text(owned),
      sqlight.text(home),
      sqlight.int(orphaned_at),
    ],
  )
}

/// Generated from src/albedo/kernel/link/sql/renumber.sql
pub fn renumber(
  db db: sqlight.Connection,
  reply_seq reply_seq: Option(Int),
  kernel kernel: String,
  reply_seq_2 reply_seq_2: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE kernel_calls SET reply_seq=reply_seq+? WHERE kernel=? AND reply_seq>=?",
    on: db,
    with: [
      sqlight.nullable(sqlight.int, reply_seq),
      sqlight.text(kernel),
      sqlight.int(reply_seq_2),
    ],
  )
}

/// Generated from src/albedo/kernel/link/sql/renumber_negative.sql
pub fn renumber_negative(
  db db: sqlight.Connection,
  delta delta: Int,
  session session: String,
  kernel kernel: String,
  start start: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE kernel_outbox SET seq=-(seq+@delta) WHERE session=@session AND kernel=@kernel AND seq>=@start",
    on: db,
    with: [
      sqlight.int(delta),
      sqlight.text(session),
      sqlight.text(kernel),
      sqlight.int(start),
    ],
  )
}

/// Generated from src/albedo/kernel/link/sql/renumber_restore.sql
pub fn renumber_restore(
  db db: sqlight.Connection,
  session session: String,
  kernel kernel: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE kernel_outbox SET seq=-seq WHERE session=@session AND kernel=@kernel AND seq<0",
    on: db,
    with: [sqlight.text(session), sqlight.text(kernel)],
  )
}

/// Generated from src/albedo/kernel/link/sql/renumber_sent.sql
pub fn renumber_sent(
  db db: sqlight.Connection,
  delta delta: Int,
  kernel kernel: String,
  first first: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE kernel_records SET out_seq = out_seq + @delta WHERE kernel = @kernel AND out_seq >= @first",
    on: db,
    with: [sqlight.int(delta), sqlight.text(kernel), sqlight.int(first)],
  )
}

/// Generated from src/albedo/kernel/link/sql/reply.sql
pub fn reply(
  db db: sqlight.Connection,
  kernel kernel: String,
  call call: String,
  reply_seq reply_seq: Option(Int),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO kernel_calls(kernel,call,reply_seq) VALUES(?,?,?) ON CONFLICT(kernel,call) DO UPDATE SET reply_seq=excluded.reply_seq",
    on: db,
    with: [
      sqlight.text(kernel),
      sqlight.text(call),
      sqlight.nullable(sqlight.int, reply_seq),
    ],
  )
}

/// Generated from src/albedo/kernel/link/sql/stage_table.sql
pub fn stage_table(db db: sqlight.Connection) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT name AS name FROM sqlite_master WHERE type='table' AND name='kernel_stages'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/kernel/link/sql/staged.sql
pub fn staged(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(KernelRow), String) {
  albedo_sqlite.rows(
    "SELECT session AS session, kernel, token, run_dir, cwd, modules, out_seq, CAST(json_object('pid',pid,'pgid',pgid,'leader',leader,'groups',json(groups)) AS TEXT) AS owned FROM kernel_stages WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
    expecting: kernel_row_decoder(),
  )
}

/// Generated from src/albedo/kernel/link/sql/stages.sql
pub fn stages(db db: sqlight.Connection) -> Result(List(KernelRow), String) {
  albedo_sqlite.rows(
    "SELECT session AS session, kernel, token, run_dir, cwd, modules, out_seq, CAST(json_object('pid',pid,'pgid',pgid,'leader',leader,'groups',json(groups)) AS TEXT) AS owned FROM kernel_stages ORDER BY rowid",
    on: db,
    with: [],
    expecting: kernel_row_decoder(),
  )
}

/// Generated from src/albedo/kernel/link/sql/trim_outbox.sql
pub fn trim_outbox(
  db db: sqlight.Connection,
  session session: String,
  kernel kernel: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM kernel_outbox WHERE session=@session AND kernel=@kernel AND seq IN ( SELECT seq FROM ( SELECT seq, SUM(octet_length(frame)) OVER retained AS total, COUNT(*) OVER retained AS position FROM kernel_outbox WHERE session=@session AND kernel=@kernel WINDOW retained AS (ORDER BY seq DESC ROWS UNBOUNDED PRECEDING) ) WHERE position > 2048 OR (position > 1 AND total > 67108864) )",
    on: db,
    with: [sqlight.text(session), sqlight.text(kernel)],
  )
}

/// Generated from src/albedo/kernel/link/sql/upgrade_kernel_links.sql
pub fn upgrade_kernel_links(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo/kernel/link/sql/upgrade_kernel_links.sql",
      #("kernel_links", [
        #(
          "groups",
          "ALTER TABLE kernel_links ADD COLUMN groups TEXT NOT NULL DEFAULT '{}';",
        ),
        #("home", "ALTER TABLE kernel_links ADD COLUMN home TEXT;"),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}
