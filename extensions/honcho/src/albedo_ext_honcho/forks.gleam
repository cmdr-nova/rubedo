//// A fork can copy the source parts Honcho acknowledged through the local
//// checkpoint. Store the mapping while both sets of transcript IDs exist.

import albedo_ext_honcho/generated/sql/ledger_sql as sql
import albedo_sqlite
import gleam/bool
import gleam/list
import gleam/option.{Some}
import gleam/result
import sqlight

pub fn record(
  db: sqlight.Connection,
  parent: String,
  branch: String,
  seqs: List(Int),
  copies: List(Int),
) -> Result(Nil, String) {
  let cutoff = list.last(seqs) |> result.unwrap(0)
  use _ <- result.try(sql.add_fork(db, branch, cutoff, parent))
  use fork <- result.try(sql.fork(db, branch))
  case fork, seqs, copies {
    [_], [s, ..ss], [c, ..cs] -> runs(db, branch, ss, cs, s, s, c - s)
    _, _, _ -> Ok(Nil)
  }
}

// Transcript positions are normally contiguous; a run needs just one row.
fn runs(
  db: sqlight.Connection,
  branch: String,
  seqs: List(Int),
  copies: List(Int),
  first: Int,
  last: Int,
  delta: Int,
) -> Result(Nil, String) {
  case seqs, copies {
    [s, ..ss], [c, ..cs] if s == last + 1 && c - s == delta ->
      runs(db, branch, ss, cs, first, s, delta)
    [s, ..ss], [c, ..cs] -> {
      use _ <- result.try(sql.add_run(db, branch, first, last, delta))
      runs(db, branch, ss, cs, s, s, c - s)
    }
    [], [] -> sql.add_run(db, branch, first, last, delta)
    _, _ -> Error("Fork positions do not match")
  }
}

pub type Step {
  Ready
  Wait
  Block(reason: String)
}

pub type Parent =
  fn(String) -> Result(sql.BindingRow, String)

fn parent(
  fork: sql.ForkRow,
  current: Parent,
) -> Result(sql.BindingRow, String) {
  use row <- result.try(current(fork.parent))
  case
    row.remote == fork.parent_remote && row.grant_token == fork.parent_grant
  {
    True -> Ok(row)
    False -> Error("The parent Honcho binding has changed")
  }
}

pub fn request(
  db: sqlight.Connection,
  row: sql.BindingRow,
  current: Parent,
) -> Result(Nil, String) {
  use fork <- result.try(
    sql.fork(db, row.session)
    |> albedo_sqlite.first("This session has no enrolled Honcho fork source"),
  )
  use <- bool.guard(
    fork.state == "cancelled",
    Error("The fork copy has been cancelled"),
  )
  use <- bool.guard(fork.state != "available", Ok(Nil))
  use _ <- result.try(parent(fork, current))
  use sent <- result.try(
    sql.has_sent(db, row.session)
    |> albedo_sqlite.first("Missing delivery state"),
  )
  case sent, row.last_delivery {
    0, 0 -> sql.request_clone(db, row.session)
    _, _ -> Error("Clone before sending the first branch message")
  }
}

/// Cancel only the copied prefix. An in-flight accepted copy may still
/// exist remotely. Ordinary branch messages retain their own retry state.
pub fn cancel(db: sqlight.Connection, session: String) -> Result(Nil, String) {
  use fork <- result.try(
    sql.fork(db, session)
    |> albedo_sqlite.first("This session has no fork copy"),
  )
  use head <- result.try(
    sql.pending(db, session) |> albedo_sqlite.optional_first,
  )
  use _ <- result.try(case fork.state, head {
    "requested", _ -> sql.unblock(db, session)
    _, Some(row) if row.copy_remote != "" -> sql.unblock(db, session)
    _, _ -> Ok(Nil)
  })
  use _ <- result.try(sql.cancel_copy(db, session))
  sql.cancel_fork(db, session)
}

pub fn prepare(
  db: sqlight.Connection,
  row: sql.BindingRow,
  current: Parent,
) -> Result(Step, String) {
  use fork <- result.try(
    sql.fork(db, row.session) |> albedo_sqlite.optional_first,
  )
  case fork {
    Some(f) if f.state == "requested" ->
      case parent(f, current) {
        Error(reason) -> Ok(Block(reason))
        Ok(p) if p.revision != f.parent_revision ->
          Ok(Block("The parent history changed after this fork"))
        Ok(p) -> {
          use pending <- result.try(
            sql.parent_pending(db, p.session, f.cutoff)
            |> albedo_sqlite.first("Missing parent delivery state"),
          )
          case
            p.clone_requested == 1
            || p.cursor < f.cutoff
            || pending == 1
            || { p.backfill_cursor >= 0 && p.backfill_cursor < p.start_seq }
          {
            True -> Ok(Wait)
            False -> {
              use _ <- result.try(sql.queue_clone(db, row.session))
              use _ <- result.map(sql.finish_clone(db, row.session))
              Ready
            }
          }
        }
      }
    _ -> Ok(Ready)
  }
}

pub fn check(
  db: sqlight.Connection,
  msg: sql.PendingRow,
  current: Parent,
) -> Result(Nil, String) {
  use fork <- result.try(
    sql.fork(db, msg.session) |> albedo_sqlite.optional_first,
  )
  case fork {
    Some(f) if f.state == "requested" -> Error("Fork copy is being prepared")
    Some(f) if msg.copy_remote != "" && msg.copy_remote == f.parent_remote ->
      parent(f, current) |> result.replace(Nil)
    _ if msg.copy_remote != "" -> Error("Fork copy source changed")
    _ -> Ok(Nil)
  }
}
