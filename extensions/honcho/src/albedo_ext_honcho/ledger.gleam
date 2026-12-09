//// A binding belongs to one destination and one uninterrupted local grant.
//// The worker compares both again when claiming each outbound write.

import albedo_bytes/ids
import albedo_bytes/scalars
import albedo_clock
import albedo_ext_honcho/config.{type Destination}
import albedo_ext_honcho/forks
import albedo_ext_honcho/generated/sql/discord_sql
import albedo_ext_honcho/generated/sql/ledger_sql as sql
import albedo_sdk/conversation_text
import albedo_sdk/follow
import albedo_sdk/history
import albedo_sdk/selection
import albedo_sdk/session_info
import albedo_sdk/sessions
import albedo_sdk/storage
import albedo_sdk/transcript
import albedo_sqlite
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

pub const tables = [
  "honcho_discord_jobs",
  "honcho_owner_epochs",
  "honcho_bindings",
  "honcho_outbox",
  "honcho_boundaries",
  "honcho_receipts",
  "honcho_forks",
  "honcho_fork_runs",
]

pub fn initialise(db: storage.Storage) -> Result(Nil, String) {
  use conn <- storage.writing(db)
  use <- storage.transaction(conn)
  use _ <- result.try(sql.initialise(conn))
  sql.add_copy_columns(conn) |> result.replace(Nil)
}

pub fn follow(
  context: follow.Context,
  change: follow.Change,
) -> Result(Nil, String) {
  let conn = context.db
  case change {
    follow.Truncated(session, keep) -> {
      use pending <- result.try(
        sql.pending(conn, session) |> albedo_sqlite.optional_first,
      )
      use _ <- result.try(case pending {
        Some(first) if first.seq > keep -> sql.unblock(conn, session)
        _ -> Ok(Nil)
      })
      use _ <- result.try(sql.truncate_outbox(conn, session, keep))
      use _ <- result.try(sql.cut_fork(conn, session, keep))
      use _ <- result.try(sql.trim_fork(conn, keep, session))
      sql.rewound(conn, session)
    }
    follow.Forked(parent, branch, _, seqs, copies) -> {
      use _ <- result.try(sql.set_boundary(
        conn,
        branch,
        list.fold(copies, 0, int.max),
        0,
      ))
      forks.record(conn, parent, branch, seqs, copies)
    }
    _ -> Ok(Nil)
  }
}

pub fn imported(
  conn: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  sql.set_boundary(conn, session, 0, 1)
}

/// Read the current Discord attachment state for `session`.
pub type Lookup =
  fn(String) -> Result(#(Option(String), String), String)

pub type Access {
  Access(storage: storage.Storage, attachment: Lookup)
}

fn owner_epoch(
  access: Access,
  session: String,
  loaded: config.Config,
) -> Result(String, String) {
  use #(bot, epoch) <- result.try(access.attachment(session))
  case config.owner_memory_allowed(loaded, bot != None) {
    False -> Error("Owner memory is disabled while a Discord bot is attached")
    True -> Ok(epoch)
  }
}

fn bound_epoch(
  conn: sqlight.Connection,
  session: String,
) -> Result(String, String) {
  discord_sql.owner_epoch(conn, session)
  |> albedo_sqlite.optional_first
  |> result.map(option.unwrap(_, ""))
}

pub fn with_default(
  access: Access,
  run: fn(sqlight.Connection, Bool) -> Result(a, String),
) -> Result(a, String) {
  selection.with_effective_default(access.storage, run)
}

pub type Opening {
  Opening(token: String, upper: Int, dest: Destination, epoch: String)
}

/// Clears queued outbound owner and Discord jobs for an active standing
/// session whose Honcho grant was revoked, preserving `honcho_bindings` and
/// `honcho_receipts` so re-enrollment and forks retain remote history.
pub fn retire_session(
  conn: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  use _ <- result.try(sql.clear_outbox(conn, session))
  discord_sql.forget_jobs(conn, session)
}

/// Build an enrollment `Opening` for a previously captured transcript boundary
/// `upper`. Only a callback on a published contribution (or explicit `/honcho
/// bind`) may acquire a grant and bind.
pub fn opening_at(
  access: Access,
  session: String,
  upper: Int,
) -> Result(Opening, String) {
  use loaded <- result.try(config.owner_config())
  let dest = config.owner_destination(loaded)
  use #(token, epoch) <- result.try(
    with_default(access, fn(conn, enabled) {
      use <- storage.transaction(conn)
      use _ <- result.try(standing(access.storage, conn, session))
      use <- bool.guard(
        !selection.deliverable_in(access.storage, conn, session, "honcho"),
        Error("Enable Honcho for this session or in the daemon defaults"),
      )
      use epoch <- result.try(owner_epoch(access, session, loaded))
      use token <- result.map(selection.acquire_effective_grant_in(
        access.storage,
        conn,
        session,
        enabled,
      ))
      #(token, epoch)
    }),
  )
  use token <- result.try(option.to_result(
    token,
    "Enable Honcho for this session or in the daemon defaults",
  ))
  Ok(Opening(token, upper, dest, epoch))
}

/// Preparing takes a snapshot but does not enroll or wake the worker. Only
/// a callback on a published contribution or explicit `/honcho bind` may use
/// this opening.
pub fn opening(access: Access, session: String) -> Result(Opening, String) {
  use _ <- result.try(config.load())
  use snapshot <- result.try(history.snapshot(access.storage, session))
  opening_at(access, session, snapshot.upper)
}

fn standing(
  db: storage.Storage,
  conn: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  use standing <- result.try(sessions.standing_in(db, conn, session))
  case standing {
    Some(session_info.Standing(False, False)) -> Ok(Nil)
    _ -> Error("Session has moved, is importing, or is unavailable")
  }
}

pub fn dest(row: sql.BindingRow) -> Destination {
  config.Destination(
    row.endpoint,
    row.workspace,
    row.human,
    row.assistant,
    config.Operator,
  )
}

pub fn bind(
  access: Access,
  session: String,
  opening: Opening,
  explicit: Bool,
) -> Result(Nil, String) {
  use loaded <- result.try(config.owner_config())
  let now = config.owner_destination(loaded)
  use <- bool.guard(
    now != opening.dest,
    Error("Honcho destination changed; use /honcho bind"),
  )
  use conn, enabled <- with_default(access)
  use <- storage.transaction(conn)
  use _ <- result.try(standing(access.storage, conn, session))
  use <- bool.guard(
    !selection.deliverable_in(access.storage, conn, session, "honcho"),
    Error("Enable Honcho for this session or in the daemon defaults"),
  )
  use token <- result.try(selection.effective_grant_in(
    access.storage,
    conn,
    session,
    enabled,
  ))
  use <- bool.guard(
    token != Some(opening.token),
    Error("Session enrollment has changed"),
  )
  use epoch <- result.try(owner_epoch(access, session, loaded))
  use <- bool.guard(
    epoch != opening.epoch,
    Error("Discord attachment changed during enrollment"),
  )
  use previous <- result.try(bound_epoch(conn, session))
  use <- bool.lazy_guard(previous != epoch, fn() {
    use <- bool.guard(
      !explicit,
      Error("Use /honcho bind to enroll for the current Discord attachment"),
    )
    use _ <- result.try(sql.forget(conn, session))
    use _ <- result.try(sql.forget_fork(conn, session))
    use _ <- result.try(sql.set_boundary(conn, session, opening.upper, 1))
    use _ <- result.try(discord_sql.remember_epoch(conn, session, epoch))
    insert(conn, session, opening, None, True)
  })
  use old <- result.try(
    sql.binding(conn, session) |> albedo_sqlite.optional_first,
  )
  case old {
    Some(row) if row.grant_token == opening.token ->
      case dest(row) == now, explicit {
        True, _ -> Ok(Nil)
        False, False -> Error("Honcho destination changed; use /honcho bind")
        False, True -> insert(conn, session, opening, old, explicit)
      }
    _ -> insert(conn, session, opening, old, explicit)
  }
}

fn insert(
  conn: sqlight.Connection,
  session: String,
  opening: Opening,
  old: Option(sql.BindingRow),
  explicit: Bool,
) -> Result(Nil, String) {
  use boundary <- result.try(
    sql.boundary(conn, session) |> albedo_sqlite.optional_first,
  )
  use <- bool.guard(
    !explicit && option.map(boundary, fn(row) { row.require_bind }) == Some(1),
    Error("Use /honcho bind to enroll this imported session"),
  )
  let floor = binding_floor(old, boundary, opening.upper)
  use _ <- result.try(case old {
    Some(_) -> sql.forget_fork(conn, session)
    None -> Ok(Nil)
  })
  use _ <- result.try(sql.set_boundary(conn, session, floor, 0))
  case old {
    Some(row) ->
      case same_destination(row, opening.dest) {
        True -> {
          // This remote session still contains acknowledged messages. Keep their
          // receipts for forks, while releasing all work from the revoked grant.
          use _ <- result.try(sql.clear_outbox(conn, session))
          sql.regrant(conn, opening.token, opening.upper, session)
        }
        False -> rebind_session(conn, session, opening, floor)
      }
    None -> rebind_session(conn, session, opening, floor)
  }
}

fn binding_floor(
  old: Option(sql.BindingRow),
  boundary: Option(sql.BoundaryRow),
  upper: Int,
) -> Int {
  case old, boundary {
    Some(_), _ -> upper
    _, Some(row) if row.require_bind == 1 -> upper
    _, Some(row) -> row.floor_seq
    _, None -> 0
  }
}

fn same_destination(row: sql.BindingRow, target: Destination) -> Bool {
  row.endpoint == target.endpoint
  && row.workspace == target.workspace
  && row.human == target.human
  && row.assistant == target.assistant
}

fn rebind_session(
  conn: sqlight.Connection,
  session: String,
  opening: Opening,
  floor: Int,
) -> Result(Nil, String) {
  use _ <- result.try(sql.forget(conn, session))
  let target = opening.dest
  sql.bind(
    conn,
    session,
    opening.token,
    target.endpoint,
    target.workspace,
    target.human,
    target.assistant,
    ids.random_hex(16),
    int.max(floor, opening.upper),
    floor,
  )
}

pub type Inspection {
  Active(sql.BindingRow)
  Inactive(String)
}

fn inspect_in(
  access: Access,
  enabled: Bool,
  conn: sqlight.Connection,
  session: String,
  loaded: Result(config.Config, String),
) -> Result(Inspection, String) {
  use status <- result.try(sessions.standing_in(access.storage, conn, session))
  use <- bool.guard(
    status != Some(session_info.Standing(False, False)),
    Ok(Inactive("Session has moved, is importing, or is unavailable")),
  )
  use grant <- result.try(selection.effective_grant_in(
    access.storage,
    conn,
    session,
    enabled,
  ))
  let deliverable =
    selection.deliverable_in(access.storage, conn, session, "honcho")
  use <- bool.lazy_guard(!deliverable || grant == None, fn() {
    use _ <- result.map(retire_session(conn, session))
    Inactive("Honcho session enrollment was revoked")
  })
  case loaded {
    Error(reason) -> Ok(Inactive(reason))
    Ok(snapshot) -> {
      use #(bot, epoch) <- result.try(access.attachment(session))
      use <- bool.guard(
        !config.owner_memory_allowed(snapshot, bot != None),
        Ok(Inactive("Owner memory is disabled while a Discord bot is attached")),
      )
      use previous <- result.try(bound_epoch(conn, session))
      use <- bool.guard(
        previous != epoch,
        Ok(Inactive(
          "Use /honcho bind to enroll for the current Discord attachment",
        )),
      )
      use rows <- result.try(sql.binding(conn, session))
      case rows {
        [] -> Ok(Inactive("Honcho session has no binding"))
        [row, ..] ->
          case
            grant == Some(row.grant_token),
            dest(row) == config.owner_destination(snapshot)
          {
            False, _ -> Ok(Inactive("Honcho session enrollment was revoked"))
            _, False ->
              Ok(Inactive("Honcho destination changed; use /honcho bind"))
            True, True -> Ok(Active(row))
          }
      }
    }
  }
}

fn required(check: Inspection) -> Result(sql.BindingRow, String) {
  case check {
    Active(row) -> Ok(row)
    Inactive(reason) -> Error(reason)
  }
}

pub fn inspection(
  access: Access,
  session: String,
) -> Result(Inspection, String) {
  let loaded = config.owner_config()
  with_default(access, fn(conn, enabled) {
    use <- storage.transaction(conn)
    inspect_in(access, enabled, conn, session, loaded)
  })
}

pub fn current_in(
  access: Access,
  enabled: Bool,
  conn: sqlight.Connection,
  session: String,
  config: config.Config,
) -> Result(sql.BindingRow, String) {
  inspect_in(access, enabled, conn, session, Ok(config))
  |> result.try(required)
}

pub fn current(
  access: Access,
  session: String,
) -> Result(sql.BindingRow, String) {
  inspection(access, session) |> result.try(required)
}

/// Scan a bounded page outside the writer. A rewind or concurrent rebind
/// invalidates the read before its messages or cursor can commit.
pub fn capture(access: Access, row: sql.BindingRow) -> Result(Bool, String) {
  use snapshot <- result.try(history.snapshot(access.storage, row.session))
  let historical =
    row.backfill_cursor >= 0 && row.backfill_cursor < row.start_seq
  let #(after, upper) = case historical {
    True -> #(row.backfill_cursor, int.min(row.start_seq, snapshot.upper))
    False -> #(row.cursor, snapshot.upper)
  }
  use <- bool.guard(!historical && after >= upper, Ok(False))
  use page <- result.try(history.conversation_page(
    access.storage,
    transcript.Snapshot(..snapshot, upper:),
    after,
    32,
  ))
  let messages =
    list.map(page.messages, fn(m) { #(m, scalars.chunks(m.text, 25_000)) })
  use d <- result.try(config.owner_config())
  use conn, enabled <- with_default(access)
  use <- storage.transaction(conn)
  use current <- result.try(current_in(access, enabled, conn, row.session, d))
  use <- bool.guard(current != row, Ok(True))
  use _ <- result.try(
    list.try_each(messages, fn(split) {
      let #(message, chunks) = split
      let peer = case message.speaker {
        conversation_text.Human -> row.human
        conversation_text.Assistant -> row.assistant
      }
      let prefix = row.remote <> "-" <> int.to_string(message.seq) <> "-"
      let timestamp = option.map(message.timestamp, albedo_clock.format_rfc3339)
      list.try_fold(chunks, 0, fn(part, chunk) {
        use _ <- result.map(sql.enqueue(
          conn,
          row.session,
          message.seq,
          part,
          peer,
          prefix <> int.to_string(part),
          chunk,
          timestamp,
        ))
        part + 1
      })
      |> result.replace(Nil)
    }),
  )
  use _ <- result.try(case historical {
    True ->
      sql.advance_backfill(
        conn,
        case page.through >= upper {
          True -> row.start_seq
          False -> page.through
        },
        row.session,
      )
    False -> sql.advance(conn, page.through, row.session)
  })
  Ok(True)
}
