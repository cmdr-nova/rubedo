//// Moving a session to another daemon, driven by the source daemon: one
//// `POST /sessions/{id}/move` records the move here and a driver process
//// carries it through `checking`, `exporting`, `copying` and `activating` to
//// `checklist`, where it waits for `finish` to disarm what still acts for the
//// sessions here, mark them moved and make the move `active`. A client that
//// goes away does not stop it, and a daemon restart resumes it from its state
//// (`resume`).
////
//// The driver reaches the target over one ssh connection running
//// `albedo_transfer_relay.py` from the staged bundle, which forwards framed
//// HTTP calls to the target's loopback daemon with that daemon's own token;
//// the token never leaves the target. robot-docs/workspaces.md has the rest.

import albedo/http/webhook_intake
import albedo/storage/mail
import albedo/transfer/forwarding
import albedo/transfer/relays
import albedo/transfer/transfers.{type Refusal, Refusal}
import albedo/workspace/ssh
import albedo_clock
import albedo_process/registry.{type Registry}
import albedo_sdk/extension
import albedo_sdk/family
import albedo_sdk/input
import albedo_sdk/letter as mail_value
import albedo_sdk/location
import albedo_sdk/profiles as configuration
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transfer.{type Occurrence, Occurrence}
import gleam/bit_array
import gleam/bool
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri
import sqlight

/// Where a move is: checking, exporting, copying and activating are driven
/// here; at the checklist the target is live and finish is waited for.
pub type MoveState {
  Checking
  Exporting
  Copying
  Activating
  Checklist
  Active
  Failed
}

fn move_state_name(state: MoveState) -> String {
  case state {
    Checking -> "checking"
    Exporting -> "exporting"
    Copying -> "copying"
    Activating -> "activating"
    Checklist -> "checklist"
    Active -> "active"
    Failed -> "failed"
  }
}

fn parse_move_state(name: String) -> Result(MoveState, Nil) {
  case name {
    "checking" -> Ok(Checking)
    "exporting" -> Ok(Exporting)
    "copying" -> Ok(Copying)
    "activating" -> Ok(Activating)
    "checklist" -> Ok(Checklist)
    "active" -> Ok(Active)
    "failed" -> Ok(Failed)
    _ -> Error(Nil)
  }
}

/// `state` as an SQL literal.
fn quoted(state: MoveState) -> String {
  "'" <> move_state_name(state) <> "'"
}

/// `states` as the inside of an SQL `IN (...)`.
fn quoted_list(states: List(MoveState)) -> String {
  list.map(states, quoted) |> string.join(",")
}

/// A move as `GET /transfers/{id}` answers it. `reason` says why a move is
/// waiting (a turn still running, the target out of reach).
pub type Move {
  Move(
    id: String,
    session: String,
    target: String,
    state: MoveState,
    reason: Option(String),
    error: Option(Refusal),
    bytes_done: Int,
    bytes_total: Int,
    target_session: Option(String),
    target_home: Option(String),
    lost: List(String),
    bindings: List(Binding),
    /// The target profile each session mapped here runs on there.
    profiles: List(#(String, String)),
  )
}

/// Something an owner (`transfer.Adapter.bindings`) armed here that would
/// still act for a moved session, which finish disarms. `error` says why a
/// disarm failed.
pub type Binding {
  Binding(
    owner: String,
    found: transfer.Binding,
    status: BindingStatus,
    error: Option(String),
  )
}

pub type BindingStatus {
  Pending
  Disarmed
  DisarmFailed
}

fn binding_status_name(status: BindingStatus) -> String {
  case status {
    Pending -> "pending"
    Disarmed -> "disarmed"
    DisarmFailed -> "failed"
  }
}

fn parse_binding_status(name: String) -> Result(BindingStatus, Nil) {
  case name {
    "pending" -> Ok(Pending)
    "disarmed" -> Ok(Disarmed)
    "failed" -> Ok(DisarmFailed)
    _ -> Error(Nil)
  }
}

/// What a session's representation says once it has moved.
pub type Moved {
  Moved(host: String, workspace: String, transfer_id: String, at: Int)
}

/// Whether a move to `target` could start now, and the daemon found there.
/// `code` is the refusal's code when one says why not.
pub type Preflight {
  Preflight(
    available: Bool,
    reason: Option(String),
    code: Option(String),
    host: String,
    protocol: Option(Int),
    home: Option(String),
    sessions: List(String),
    runs_there: List(RunsThere),
  )
}

/// Whether one session of a move can run on the target: its profile there
/// offering its model, else why not and which other profiles there offer it.
pub type RunsThere {
  RunsThere(
    session: String,
    name: String,
    ok: Bool,
    profile: String,
    model: String,
    reason: Option(String),
    alternatives: List(String),
  )
}

pub const schema =
  "CREATE TABLE IF NOT EXISTS moves(id TEXT PRIMARY KEY,session TEXT NOT NULL,target TEXT NOT NULL,state TEXT NOT NULL CHECK(state IN ('checking','exporting','copying','activating','checklist','active','failed')),reason TEXT,error_code TEXT,error_detail TEXT,bytes_done INTEGER NOT NULL DEFAULT 0,bytes_total INTEGER NOT NULL DEFAULT 0,target_session TEXT,target_home TEXT,lost TEXT NOT NULL DEFAULT '[]',created_at INTEGER NOT NULL,updated_at INTEGER NOT NULL);CREATE TABLE IF NOT EXISTS move_occurrences(move TEXT NOT NULL,kind TEXT NOT NULL,origin TEXT NOT NULL,key TEXT NOT NULL,PRIMARY KEY(move,kind,origin,key)) WITHOUT ROWID;"

/// The moves ledger, and the `moved` column of `sessions`. A move records the
/// sessions it carries and when their export began (`since`, ms) as it starts
/// exporting, and its bindings from the checklist on.
pub fn initialise(ledger: store.Store) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    use _ <- result.try(store.exec(db, schema))
    use _ <- result.try(
      store.add_columns(db, "moves", [
        #("sessions", "TEXT NOT NULL DEFAULT '[]'"),
        #("since", "INTEGER"),
        #("bindings", "TEXT NOT NULL DEFAULT '[]'"),
        #("profiles", "TEXT NOT NULL DEFAULT '{}'"),
      ]),
    )
    store.add_columns(db, "sessions", [#("moved", "TEXT")])
  })
}

// ---- records ----------------------------------------------------------------

/// The moved record of a session, or None while it lives here.
pub fn moved(
  ledger: store.Store,
  session: String,
) -> Result(Option(Moved), String) {
  use rows <- result.try(store.read(
    ledger,
    "SELECT moved FROM sessions WHERE id=? AND moved IS NOT NULL",
    [sqlight.text(session)],
    decode.field(0, decode.string, decode.success),
  ))
  case rows {
    [] -> Ok(None)
    [text, ..] ->
      json.parse(text, {
        use host <- decode.field("host", decode.string)
        use workspace <- decode.field("workspace", decode.string)
        use transfer_id <- decode.field("transfer_id", decode.string)
        use at <- decode.field("at", decode.int)
        decode.success(Moved(host, workspace, transfer_id, at))
      })
      |> result.map(Some)
      |> result.replace_error("the session's moved record does not parse")
  }
}

/// The `moved` and `move_pending` fields of a session's representation.
pub fn moved_field(
  ledger: store.Store,
  session: String,
) -> List(#(String, json.Json)) {
  let record = moved(ledger, session) |> result.unwrap(None)
  let pending =
    store.read(
      ledger,
      "SELECT m.id,m.target FROM moves m,json_each(m.sessions) s WHERE m.state="
        <> quoted(Checklist)
        <> " AND s.value=?",
      [sqlight.text(session)],
      {
        use id <- decode.field(0, decode.string)
        use target <- decode.field(1, decode.string)
        decode.success(#(id, target))
      },
    )
    |> result.unwrap([])
    |> list.first
    |> option.from_result
  [
    #(
      "moved",
      json.nullable(record, fn(record) {
        json.object([
          #("host", json.string(record.host)),
          #("workspace", json.string(record.workspace)),
          #("transfer_id", json.string(record.transfer_id)),
          #("at", json.string(albedo_clock.format_rfc3339(record.at))),
        ])
      }),
    ),
    #(
      "move_pending",
      json.nullable(pending, fn(pending) {
        json.object([
          #("transfer_id", json.string(pending.0)),
          #("host", json.string(relays.target_host(pending.1))),
        ])
      }),
    ),
  ]
}

/// What a moved session answers to new input.
pub fn refusal(record: Moved) -> Refusal {
  Refusal(
    "session_moved",
    "this session moved to "
      <> record.host
      <> " ("
      <> record.workspace
      <> "); continue it there",
  )
}

pub fn read(ledger: store.Store, id: String) -> Result(Move, Refusal) {
  use rows <- result.try(
    store.read(
      ledger,
      "SELECT id,session,target,state,reason,error_code,error_detail,bytes_done,bytes_total,target_session,target_home,lost,bindings,profiles FROM moves WHERE id=?",
      [sqlight.text(id)],
      move_row(),
    )
    |> storage,
  )
  case rows {
    [move, ..] -> Ok(move)
    [] -> Error(Refusal("transfer_not_found", "no such move here"))
  }
}

fn move_state() -> decode.Decoder(MoveState) {
  use name <- decode.then(decode.string)
  case parse_move_state(name) {
    Ok(state) -> decode.success(state)
    Error(Nil) -> decode.failure(Checking, "move state")
  }
}

fn move_row() -> decode.Decoder(Move) {
  use id <- decode.field(0, decode.string)
  use session <- decode.field(1, decode.string)
  use target <- decode.field(2, decode.string)
  use state <- decode.field(3, move_state())
  use reason <- decode.field(4, decode.optional(decode.string))
  use code <- decode.field(5, decode.optional(decode.string))
  use detail <- decode.field(6, decode.optional(decode.string))
  use bytes_done <- decode.field(7, decode.int)
  use bytes_total <- decode.field(8, decode.int)
  use target_session <- decode.field(9, decode.optional(decode.string))
  use target_home <- decode.field(10, decode.optional(decode.string))
  use lost <- decode.field(11, decode.string)
  use bindings <- decode.field(12, decode.string)
  use profiles <- decode.field(13, decode.string)
  let profiles =
    json.parse(profiles, decode.dict(decode.string, decode.string))
    |> result.map(dict.to_list)
    |> result.unwrap([])
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  let bindings =
    json.parse(bindings, decode.list(binding_decoder())) |> result.unwrap([])
  let error = case code {
    Some(code) -> Some(Refusal(code, option.unwrap(detail, "")))
    None -> None
  }
  let lost = json.parse(lost, decode.list(decode.string)) |> result.unwrap([])
  decode.success(Move(
    id,
    session,
    target,
    state,
    reason,
    error,
    bytes_done,
    bytes_total,
    target_session,
    target_home,
    lost,
    bindings,
    profiles,
  ))
}

fn profiles_json(profiles: List(#(String, String))) -> String {
  profiles
  |> list.map(fn(pair) { #(pair.0, json.string(pair.1)) })
  |> json.object
  |> json.to_string
}

fn binding_decoder() -> decode.Decoder(Binding) {
  use owner <- decode.field("owner", decode.string)
  use kind <- decode.field("kind", decode.string)
  use id <- decode.field("id", decode.string)
  use session <- decode.field("session", decode.string)
  use label <- decode.field("label", decode.string)
  use detail <- decode.field("detail", decode.string)
  use old_url <- decode.field("old_url", decode.optional(decode.string))
  use new_url <- decode.field("new_url", decode.optional(decode.string))
  use locate <- decode.field("locate", decode.optional(decode.string))
  use status <- decode.field("status", decode.string)
  let status = parse_binding_status(status) |> result.unwrap(Pending)
  use error <- decode.field("error", decode.optional(decode.string))
  let kind = transfer.parse_kind(kind) |> result.unwrap(transfer.Schedule)
  let found =
    transfer.Binding(kind, id, session, label, detail, old_url, new_url, locate)
  decode.success(Binding(owner, found, status, error))
}

/// A binding as the API shows it; the ledger also keeps its owner, session
/// and route on the target.
fn binding_fields(binding: Binding) -> List(#(String, json.Json)) {
  let found = binding.found
  [
    #("kind", json.string(transfer.kind_name(found.kind))),
    #("id", json.string(found.id)),
    #("label", json.string(found.label)),
    #("detail", json.string(found.detail)),
    #("old_url", json.nullable(found.old_url, json.string)),
    #("new_url", json.nullable(found.new_url, json.string)),
    #("status", json.string(binding_status_name(binding.status))),
    #("error", json.nullable(binding.error, json.string)),
  ]
}

fn stored_bindings(bindings: List(Binding)) -> String {
  json.array(bindings, fn(binding) {
    json.object([
      #("owner", json.string(binding.owner)),
      #("session", json.string(binding.found.session)),
      #("locate", json.nullable(binding.found.locate, json.string)),
      ..binding_fields(binding)
    ])
  })
  |> json.to_string
}

pub fn encode(move: Move) -> json.Json {
  json.object([
    #("id", json.string(move.id)),
    #("session_id", json.string(move.session)),
    #("target", json.string(move.target)),
    #("state", json.string(move_state_name(move.state))),
    #("reason", json.nullable(move.reason, json.string)),
    #(
      "progress",
      json.object([
        #("bytes_done", json.int(move.bytes_done)),
        #("bytes_total", json.int(move.bytes_total)),
      ]),
    ),
    #(
      "error",
      json.nullable(move.error, fn(error) {
        json.object([
          #("code", json.string(error.code)),
          #("detail", json.string(error.detail)),
        ])
      }),
    ),
    #("target_session_id", json.nullable(move.target_session, json.string)),
    #("target_home", json.nullable(move.target_home, json.string)),
    #("lost", json.array(move.lost, json.string)),
    #(
      "bindings",
      json.array(move.bindings, fn(binding) {
        json.object(binding_fields(binding))
      }),
    ),
  ])
}

// ---- starting ---------------------------------------------------------------

/// Records a move of `session` to `target` under `id` and starts its driver.
/// `profiles` maps sessions to the target's profile they run on there. A
/// repeat of the same move answers it as it stands.
pub fn start(
  home: String,
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  id: String,
  session: String,
  target: String,
  profiles: List(#(String, String)),
) -> Result(Move, Refusal) {
  use _ <- result.try(transfers.valid_id(id))
  use #(_, path) <- result.try(relays.remote(target))
  let target = location.to_string(path)
  let profiles = list.sort(profiles, fn(a, b) { string.compare(a.0, b.0) })
  let mapping = profiles_json(profiles)
  use prior <- result.try(case read(ledger, id) {
    Ok(move) -> Ok(Some(move))
    Error(Refusal("transfer_not_found", _)) -> Ok(None)
    Error(refusal) -> Error(refusal)
  })
  case prior {
    Some(move)
      if move.session == session
      && move.target == target
      && move.profiles == profiles
    -> {
      launch(home, ledger, adapters, id)
      Ok(move)
    }
    Some(_) ->
      Error(Refusal(
        "transfer_conflict",
        "this transfer id already names another move",
      ))
    None -> {
      use _ <- result.try(case moved(ledger, session) |> storage {
        Ok(Some(record)) -> Error(refusal(record))
        Ok(None) -> Ok(Nil)
        Error(refusal) -> Error(refusal)
      })
      use running <- result.try(
        store.read(
          ledger,
          "SELECT id FROM moves WHERE session=? AND state NOT IN ("
            <> quoted_list([Active, Failed])
            <> ")",
          [sqlight.text(session)],
          decode.field(0, decode.string, decode.success),
        )
        |> storage,
      )
      use <- bool.guard(
        running != [],
        Error(Refusal(
          "move_in_progress",
          "this session is already moving ("
            <> string.join(running, ", ")
            <> ")",
        )),
      )
      use exists <- result.try(
        store.read(
          ledger,
          "SELECT 1 FROM sessions WHERE id=?",
          [sqlight.text(session)],
          decode.field(0, decode.int, decode.success),
        )
        |> storage,
      )
      use <- bool.guard(
        exists == [],
        Error(Refusal("session_not_found", "session not found")),
      )
      // A session busy now is checked at activation instead.
      use _ <- result.try(
        case store.snapshot(ledger, transfers.scope(_, session)) {
          Ok(#(_, _, sessions)) ->
            case
              list.find(profiles, fn(pair) { !list.contains(sessions, pair.0) })
            {
              Ok(#(outside, _)) ->
                Error(Refusal(
                  "profile_unavailable",
                  outside <> " is not part of this move",
                ))
              Error(_) -> Ok(Nil)
            }
          Error(_) -> Ok(Nil)
        },
      )
      let now = albedo_clock.system_ms()
      use _ <- result.try(
        store.write(
          ledger,
          "INSERT INTO moves(id,session,target,state,profiles,created_at,updated_at) VALUES(?,?,?,"
            <> quoted(Checking)
            <> ",?,?,?)",
          [
            sqlight.text(id),
            sqlight.text(session),
            sqlight.text(target),
            sqlight.text(mapping),
            sqlight.int(now),
            sqlight.int(now),
          ],
        )
        |> storage,
      )
      launch(home, ledger, adapters, id)
      read(ledger, id)
    }
  }
}

/// Starts a driver for every move a stopped daemon left unfinished.
pub fn resume(
  home: String,
  ledger: store.Store,
  adapters: List(transfer.Adapter),
) -> Result(Nil, String) {
  use unfinished <- result.try(store.read(
    ledger,
    "SELECT id FROM moves WHERE state NOT IN ("
      <> quoted_list([Checklist, Active, Failed])
      <> ")",
    [],
    decode.field(0, decode.string, decode.success),
  ))
  list.each(unfinished, launch(home, ledger, adapters, _))
  collect_all(ledger)
  Ok(Nil)
}

/// Starts a collector for every target sessions moved to, unless one runs;
/// each stops at once when nothing here is related to what moved there.
pub fn collect_all(ledger: store.Store) -> Nil {
  store.read(
    ledger,
    "SELECT DISTINCT target FROM moves WHERE state IN ("
      <> quoted_list([Checklist, Active])
      <> ")",
    [],
    decode.field(0, decode.string, decode.success),
  )
  |> result.unwrap([])
  |> list.each(collect(ledger, _))
}

fn launch(
  home: String,
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  id: String,
) -> Nil {
  process.spawn_unlinked(fn() {
    case claim(id) {
      True -> drive(Driver(home, ledger, adapters, id), None, Attempts(0, 0))
      False -> Nil
    }
  })
  Nil
}

// ---- preflight --------------------------------------------------------------

const preflight_ssh_ms = 5000

/// The relay starts in the host's login shell, which reads the user's
/// profile, on a second ssh session: as much work as the probe, so as long.
/// A relay still starting has not shown the daemon out of reach.
const preflight_relay_open_ms = 5000

/// A call to a daemon the relay reached.
const preflight_call_ms = 2500

/// A target lists a profile's models within one first fetch (8 s).
const preflight_runs_ms = 10_000

/// Whether `session` could move to `target` now, answered within the 30 s
/// the terminal client waits even when every step is slow: the session's
/// scope at rest, the target's daemon reachable over ssh, its transfer
/// protocol this daemon's, its schema taking what the export would send,
/// and every session in scope able to run there.
pub fn preflight(
  ledger: store.Store,
  home_dir: String,
  adapters: List(transfer.Adapter),
  session: String,
  target: String,
) -> Result(Preflight, Refusal) {
  preflight_with(ledger, home_dir, adapters, session, target, relays.connect)
}

/// `preflight`, reaching the target through `connect`.
pub fn preflight_with(
  ledger: store.Store,
  home_dir: String,
  adapters: List(transfer.Adapter),
  session: String,
  target: String,
  connect: relays.Connector,
) -> Result(Preflight, Refusal) {
  use #(ssh_target, parsed) <- result.try(relays.remote(target))
  let host = relays.host_name(parsed)
  let found = Preflight(False, None, None, host, None, None, [], [])
  use moved <- result.try(moved(ledger, session) |> storage)
  use scope <- result.try(
    case store.snapshot(ledger, transfers.scope(_, session)) {
      Ok(#(_, _, sessions)) -> Ok(Ok(sessions))
      Error(Refusal("session_busy", _) as busy) -> Ok(Error(busy))
      Error(refusal) -> Error(refusal)
    },
  )
  case moved, scope {
    Some(record), _ -> Ok(unavailable(found, relays.Refused(refusal(record))))
    None, Error(busy) -> Ok(unavailable(found, relays.Refused(busy)))
    None, Ok(sessions) -> {
      let found = Preflight(..found, sessions:)
      case
        connect(
          ssh_target,
          host,
          preflight_ssh_ms,
          preflight_relay_open_ms,
          relays.unobserved,
        )
      {
        Error(trouble) -> Ok(unavailable(found, trouble))
        Ok(relay) -> {
          let found = Preflight(..found, home: Some(relay.home))
          let answer =
            reached(ledger, home_dir, adapters, session, relay, found)
          relays.close(relay)
          Ok(answer)
        }
      }
    }
  }
}

/// `found` unavailable for `trouble`, with its code when it is a refusal.
fn unavailable(found: Preflight, trouble: relays.Trouble) -> Preflight {
  let code = case trouble {
    relays.Refused(refusal) -> Some(refusal.code)
    relays.Transport(_) | relays.Flaky(_) -> None
  }
  Preflight(
    ..found,
    available: False,
    reason: Some(relays.describe(trouble)),
    code:,
  )
}

/// The preflight's checks on a target it reached.
fn reached(
  ledger: store.Store,
  home_dir: String,
  adapters: List(transfer.Adapter),
  session: String,
  relay: relays.Relay,
  found: Preflight,
) -> Preflight {
  case relays.target_protocol(relay, preflight_call_ms) {
    Error(trouble) -> unavailable(found, trouble)
    Ok(theirs) -> {
      let found = Preflight(..found, protocol: Some(theirs))
      let checked = {
        use _ <- result.try(
          relays.compatible(found.host, theirs)
          |> result.map_error(relays.Refused),
        )
        use _ <- result.try(takes_export(
          ledger,
          home_dir,
          adapters,
          session,
          relay,
        ))
        runs_there(
          ledger,
          home_dir,
          relay,
          found.host,
          found.sessions,
          [],
          preflight_runs_ms,
        )
      }
      case checked {
        Error(trouble) -> unavailable(found, trouble)
        Ok(runs) -> {
          let reason = cannot_run(runs)
          let code = option.map(reason, fn(_) { "profile_unavailable" })
          Preflight(
            ..found,
            available: reason == None,
            reason:,
            code:,
            runs_there: runs,
          )
        }
      }
    }
  }
}

/// A target's check reads table columns only.
const preflight_check_ms = 5000

/// Whether the target would take what this daemon exports for `session`,
/// its rows and its files' owners, asked of its `POST /transfers/check`,
/// which writes nothing there. A target from before that route (404 or 405)
/// can't say, so the move is offered and its staging refuses what it lacks.
fn takes_export(
  ledger: store.Store,
  home: String,
  adapters: List(transfer.Adapter),
  session: String,
  relay: relays.Relay,
) -> Result(Nil, relays.Trouble) {
  use segments <- result.try(
    transfers.shape(ledger, home, adapters, session)
    |> result.map_error(relays.Refused),
  )
  use answer <- result.try(relays.call(
    relay,
    "POST",
    "/transfers/check",
    "application/json",
    bit_array.from_string(transfers.encode_shape(segments)),
    preflight_check_ms,
  ))
  case answer.0 {
    404 | 405 -> Ok(Nil)
    _ ->
      case relays.answered(answer, decode.success(Nil)) {
        Error(relays.Refused(refusal)) ->
          Error(relays.Refused(relays.checked(refusal)))
        other -> other
      }
  }
}

fn remote_path(target: location.Location) -> String {
  case target {
    location.Remote(_, _, path) -> path
    location.Local(path) -> path
  }
}

/// The reason of the first session that can't run there and has no other
/// profile to run on.
fn cannot_run(runs: List(RunsThere)) -> Option(String) {
  list.find_map(runs, fn(run) {
    case run.ok, run.alternatives, run.reason {
      False, [], Some(reason) -> Ok(reason)
      _, _, _ -> Error(Nil)
    }
  })
  |> option.from_result
}

/// Asks the target whether each of `sessions` can run there on its profile,
/// or on the one `profiles` maps it to.
fn runs_there(
  ledger: store.Store,
  home: String,
  relay: relays.Relay,
  host: String,
  sessions: List(String),
  profiles: List(#(String, String)),
  timeout_ms: Int,
) -> Result(List(RunsThere), relays.Trouble) {
  use wants <- result.try(wanted(ledger, home, sessions, profiles) |> retried)
  let body =
    json.object([#("sessions", json.array(wants, want_json))]) |> json.to_string
  let answer = {
    use session <- decode.field("session_id", decode.string)
    use ok <- decode.field("ok", decode.bool)
    use problem <- decode.field("problem", decode.optional(decode.string))
    use alternatives <- decode.field("alternatives", decode.list(decode.string))
    decode.success(#(session, ok, problem, alternatives))
  }
  use answers <- result.try(relays.call_json_within(
    relay,
    "POST",
    "/transfers/runs-there",
    body,
    decode.field("sessions", decode.list(answer), decode.success),
    timeout_ms,
  ))
  list.map(wants, fn(want) {
    let #(session, profile, model) = want
    let #(ok, problem, alternatives) =
      list.find_map(answers, fn(found) {
        case found.0 == session {
          True -> Ok(#(found.1, found.2, found.3))
          False -> Error(Nil)
        }
      })
      |> result.unwrap(#(False, Some("no_profile"), []))
    let reason = case ok, problem {
      True, _ -> None
      False, Some("no_model") ->
        Some(host <> "'s " <> profile <> " profile does not list " <> model)
      False, _ ->
        Some(host <> " has no " <> profile <> " profile: sign in there first")
    }
    RunsThere(
      session,
      family.name_of(storage.host(ledger), session),
      ok,
      profile,
      model,
      reason,
      alternatives,
    )
  })
  |> Ok
}

/// Each session's (id, profile, model): the profile `profiles` maps it to,
/// else its own (a legacy session's is the flat config's).
fn wanted(
  ledger: store.Store,
  home: String,
  sessions: List(String),
  profiles: List(#(String, String)),
) -> Result(List(#(String, String, String)), String) {
  use rows <- result.try(
    store.read(
      ledger,
      "SELECT id,COALESCE(provider,''),model FROM sessions WHERE id IN (SELECT value FROM json_each(?))",
      [sqlight.text(json.to_string(json.array(sessions, json.string)))],
      {
        use id <- decode.field(0, decode.string)
        use provider <- decode.field(1, decode.string)
        use model <- decode.field(2, decode.string)
        decode.success(#(id, provider, model))
      },
    ),
  )
  list.filter_map(sessions, fn(session) {
    list.find(rows, fn(row) { row.0 == session })
  })
  |> list.map(fn(row) {
    let #(id, provider, model) = row
    let profile = case list.key_find(profiles, id), provider {
      Ok(mapped), _ -> mapped
      Error(_), "" ->
        configuration.legacy(home)
        |> result.map(fn(found) { found.name })
        |> result.unwrap("")
      Error(_), own -> own
    }
    #(id, profile, model)
  })
  |> Ok
}

fn want_json(want: #(String, String, String)) -> json.Json {
  json.object([
    #("session_id", json.string(want.0)),
    #("profile", json.string(want.1)),
    #("model", json.string(want.2)),
  ])
}

// ---- the driver -------------------------------------------------------------

type Driver {
  Driver(
    home: String,
    ledger: store.Store,
    adapters: List(transfer.Adapter),
    id: String,
  )
}

/// What a step did: moved the state on, or waits (a turn still running).
type Step {
  Next
  Waiting(String)
}

/// Consecutive troubles: transport ones only slow the retries down (a
/// laptop asleep, wifi gone), flaky ones end the move after `flaky_limit`.
type Attempts {
  Attempts(transport: Int, flaky: Int)
}

const settle_ms = 1000

const poll_ms = 500

const flaky_limit = 5

const relay_open_ms = 30_000

fn drive(
  driver: Driver,
  relay: Option(relays.Relay),
  attempts: Attempts,
) -> Nil {
  case read(driver.ledger, driver.id) {
    Ok(Move(state: Checking, ..) as move)
    | Ok(Move(state: Exporting, ..) as move)
    | Ok(Move(state: Copying, ..) as move)
    | Ok(Move(state: Activating, ..) as move) -> {
      let stepped = {
        use relay <- result.try(case relay {
          Some(relay) -> Ok(relay)
          None -> reach(driver, move)
        })
        advance(driver, move, relay)
        |> result.map(fn(step) { #(relay, step) })
        |> result.map_error(fn(trouble) {
          relays.close(relay)
          trouble
        })
      }
      case stepped {
        Ok(#(relay, Next)) -> drive(driver, Some(relay), Attempts(0, 0))
        Ok(#(relay, Waiting(reason))) -> {
          let _ = case move.reason == Some(reason) {
            True -> Ok(Nil)
            False -> note(driver, Some(reason))
          }
          albedo_clock.sleep(settle_ms)
          drive(driver, Some(relay), attempts)
        }
        Error(relays.Refused(refusal)) -> {
          let _ = fail(driver, refusal)
          Nil
        }
        Error(relays.Flaky(why)) if attempts.flaky + 1 >= flaky_limit -> {
          let _ = fail(driver, Refusal("move_failed", why))
          Nil
        }
        Error(relays.Flaky(why)) -> {
          let _ = note(driver, Some(why <> "; trying again"))
          albedo_clock.sleep(relays.backoff(attempts.flaky))
          drive(driver, None, Attempts(..attempts, flaky: attempts.flaky + 1))
        }
        Error(relays.Transport(why)) -> {
          let _ = note(driver, Some(why <> "; trying again"))
          albedo_clock.sleep(relays.backoff(attempts.transport))
          drive(
            driver,
            None,
            Attempts(..attempts, transport: attempts.transport + 1),
          )
        }
      }
    }
    // Finished, failed, or the store gone with the daemon.
    _ ->
      case relay {
        Some(relay) -> relays.close(relay)
        None -> Nil
      }
  }
}

/// The relay to the move's target, checked to speak this daemon's protocol.
/// The move's `reason` names each wait on the way.
fn reach(driver: Driver, move: Move) -> Result(relays.Relay, relays.Trouble) {
  use #(ssh_target, parsed) <- result.try(
    relays.remote(move.target) |> result.map_error(relays.Refused),
  )
  let host = relays.host_name(parsed)
  let waiting = fn(reason) {
    let _ = note(driver, Some(reason))
    Nil
  }
  use relay <- result.try(relays.connect(
    ssh_target,
    host,
    ssh.boot_wait_ms,
    relay_open_ms,
    waiting,
  ))
  let checked = {
    waiting("asking the albedo daemon on " <> host <> " for its protocol")
    use theirs <- result.try(relays.target_protocol(relay, relays.call_ms))
    relays.compatible(host, theirs) |> result.map_error(relays.Refused)
  }
  case checked {
    Ok(_) -> {
      let _ = note(driver, None)
      Ok(relay)
    }
    Error(trouble) -> {
      relays.close(relay)
      Error(trouble)
    }
  }
}

fn advance(
  driver: Driver,
  move: Move,
  relay: relays.Relay,
) -> Result(Step, relays.Trouble) {
  let ledger = driver.ledger
  case move.state {
    Checking ->
      case store.snapshot(ledger, transfers.scope(_, move.session)) {
        // From here on what these sessions run is reported to the target at
        // finish (`ran_schedule`, `occurrences`).
        Ok(#(_, _, sessions)) ->
          store.write(
            ledger,
            "UPDATE moves SET state="
              <> quoted(Exporting)
              <> ",reason=NULL,sessions=?,since=?,updated_at=? WHERE id=?",
            [
              sqlight.text(json.to_string(json.array(sessions, json.string))),
              sqlight.int(albedo_clock.system_ms()),
              sqlight.int(albedo_clock.system_ms()),
              sqlight.text(driver.id),
            ],
          )
          |> retried
          |> result.replace(Next)
        Error(Refusal("session_busy", detail)) -> Ok(Waiting(detail))
        Error(refusal) -> Error(relays.Refused(refusal))
      }
    Exporting ->
      case
        transfers.export(
          ledger,
          driver.home,
          driver.adapters,
          driver.id,
          move.session,
        )
      {
        Error(Refusal("session_busy", detail)) -> {
          use _ <- result.try(set_state(driver, Checking))
          Ok(Waiting(detail))
        }
        Error(refusal) -> Error(relays.Refused(refusal))
        Ok(_) -> {
          use status <- result.try(stage(driver, move, relay))
          use _ <- result.try(
            store.write(
              ledger,
              "UPDATE moves SET state="
                <> quoted(Copying)
                <> ",reason=NULL,bytes_total=?,bytes_done=?,updated_at=? WHERE id=?",
              [
                sqlight.int(status.bytes),
                sqlight.int(int.sum(status.received)),
                sqlight.int(albedo_clock.system_ms()),
                sqlight.text(driver.id),
              ],
            )
            |> retried,
          )
          Ok(Next)
        }
      }
    Copying -> {
      use status <- result.try(stage(driver, move, relay))
      use _ <- result.try(copy(driver, relay, status))
      case
        relays.call_json(
          relay,
          "POST",
          imports(driver.id) <> "/ready",
          "",
          import_status(),
        )
      {
        Ok(_) -> set_state(driver, Activating)
        // A segment that failed its check was dropped there: send it again.
        Error(relays.Refused(Refusal(code, detail)))
          if code == "segment_invalid" || code == "segment_incomplete"
        -> Error(relays.Flaky(detail))
        Error(trouble) -> Error(trouble)
      }
    }
    Activating | Checklist | Active | Failed -> activate(driver, move, relay)
  }
}

/// The target's status for this transfer, staging the manifest there first
/// (a repeat answers what already arrived).
fn stage(
  driver: Driver,
  move: Move,
  relay: relays.Relay,
) -> Result(Status, relays.Trouble) {
  use manifest <- result.try(
    transfers.exported(driver.ledger, driver.id)
    |> result.map_error(relays.Refused),
  )
  use #(_, parsed) <- result.try(
    relays.remote(move.target) |> result.map_error(relays.Refused),
  )
  relays.call_json(
    relay,
    "PUT",
    imports(driver.id)
      <> "?workspace="
      <> uri.percent_encode(remote_path(parsed)),
    manifest,
    import_status(),
  )
  |> result.map_error(fn(trouble) {
    case trouble {
      relays.Refused(refusal) -> relays.Refused(relays.staged(refusal))
      _ -> trouble
    }
  })
}

/// Sends every segment from where the target's copy ends.
fn copy(
  driver: Driver,
  relay: relays.Relay,
  status: Status,
) -> Result(Nil, relays.Trouble) {
  use manifest <- result.try(
    transfers.exported(driver.ledger, driver.id)
    |> result.try(transfers.decode_manifest)
    |> result.map_error(relays.Refused),
  )
  let have = fn(index) {
    list.drop(status.received, index) |> list.first |> result.unwrap(0)
  }
  manifest.entries
  |> list.index_map(fn(entry, index) { #(index, entry.segment.bytes) })
  |> list.try_fold(int.sum(status.received), fn(done, segment) {
    let #(index, bytes) = segment
    send(driver, relay, index, have(index), bytes, done)
  })
  |> result.replace(Nil)
}

/// Sends segment `index` from `offset` to its end, recording progress after
/// each chunk; answers the bytes done overall.
fn send(
  driver: Driver,
  relay: relays.Relay,
  index: Int,
  offset: Int,
  bytes: Int,
  done: Int,
) -> Result(Int, relays.Trouble) {
  use <- bool.guard(offset >= bytes, Ok(done))
  use chunk <- result.try(
    transfers.export_chunk(driver.ledger, driver.home, driver.id, index, offset)
    |> result.map_error(relays.Refused),
  )
  let size = bit_array.byte_size(chunk)
  use <- bool.guard(
    size == 0,
    Error(relays.Flaky(
      "segment " <> int.to_string(index) <> " ended early here",
    )),
  )
  use answer <- result.try(relays.call(
    relay,
    "PUT",
    imports(driver.id)
      <> "/segments/"
      <> int.to_string(index)
      <> "?offset="
      <> int.to_string(offset),
    "application/octet-stream",
    chunk,
    relays.call_ms,
  ))
  use _ <- result.try(relays.answered(answer, import_status()))
  let done = done + size
  use _ <- result.try(
    store.write(
      driver.ledger,
      "UPDATE moves SET bytes_done=?,reason=NULL,updated_at=? WHERE id=?",
      [
        sqlight.int(done),
        sqlight.int(albedo_clock.system_ms()),
        sqlight.text(driver.id),
      ],
    )
    |> retried,
  )
  send(driver, relay, index, offset + size, bytes, done)
}

/// Asks the target to activate the ready import (a repeat is harmless), waits
/// for it to go live, then lists what finish will disarm here and waits at
/// the checklist; the sessions here stay live until then.
fn activate(
  driver: Driver,
  move: Move,
  relay: relays.Relay,
) -> Result(Step, relays.Trouble) {
  use current <- result.try(relays.call_json(
    relay,
    "GET",
    imports(driver.id),
    "",
    import_status(),
  ))
  use body <- result.try(case current.state {
    transfers.Ready -> checked_profiles(driver, move, relay)
    _ -> Ok("")
  })
  use _ <- result.try(relays.call_json(
    relay,
    "POST",
    imports(driver.id) <> "/activate",
    body,
    import_status(),
  ))
  use status <- result.try(settled(driver, relay))
  use sessions <- result.try(sessions(driver.ledger, driver.id) |> retried)
  use _ <- result.try(record_relatives(driver, relay, sessions))
  use bindings <- result.try(
    armed(driver.ledger, driver.adapters, sessions) |> retried,
  )
  let bindings = list.map(bindings, located(relay, _))
  use _ <- result.try(
    store.write(
      driver.ledger,
      "UPDATE moves SET state="
        <> quoted(Checklist)
        <> ",reason=NULL,bytes_done=bytes_total,target_session=?,target_home=?,lost=?,bindings=?,updated_at=? WHERE id=?",
      [
        sqlight.nullable(sqlight.text, status.session),
        sqlight.nullable(sqlight.text, status.home),
        sqlight.text(json.to_string(json.array(status.lost, json.string))),
        sqlight.text(stored_bindings(bindings)),
        sqlight.int(albedo_clock.system_ms()),
        sqlight.text(driver.id),
      ],
    )
    |> retried,
  )
  // Letters the target's sessions write to their relatives here wait there
  // until this daemon collects them.
  collect(driver.ledger, move.target)
  Ok(Next)
}

/// Tells the target which relatives of the moved sessions stay here, so
/// "parent" and their names keep resolving there.
fn record_relatives(
  driver: Driver,
  relay: relays.Relay,
  sessions: List(String),
) -> Result(Nil, relays.Trouble) {
  let moved = json.to_string(json.array(sessions, json.string))
  use found <- result.try(
    store.read(
      driver.ledger,
      "SELECT f.session,f.parent,'parent',NULL FROM session_family f WHERE f.session IN (SELECT value FROM json_each(?1)) AND f.parent NOT IN (SELECT value FROM json_each(?1)) UNION ALL SELECT f.parent,f.session,'child',f.name FROM session_family f WHERE f.parent IN (SELECT value FROM json_each(?1)) AND f.session NOT IN (SELECT value FROM json_each(?1)) UNION ALL SELECT m.session,s.session,'sibling',s.name FROM session_family m JOIN session_family s ON s.parent=m.parent AND s.session<>m.session WHERE m.session IN (SELECT value FROM json_each(?1)) AND s.session NOT IN (SELECT value FROM json_each(?1))",
      [sqlight.text(moved)],
      {
        use session <- decode.field(0, decode.string)
        use member <- decode.field(1, decode.string)
        use relation <- decode.field(2, decode.string)
        use name <- decode.field(3, decode.optional(decode.string))
        decode.success(#(session, member, relation, name))
      },
    )
    |> retried,
  )
  use <- bool.guard(found == [], Ok(Nil))
  let stub = fn(found: #(String, String, String, Option(String))) {
    let #(session, member, relation, name) = found
    json.object([
      #("session_id", json.string(session)),
      #("member", json.string(member)),
      #("relation", json.string(relation)),
      #(
        "name",
        json.string(
          option.lazy_unwrap(name, fn() {
            family.name_of(storage.host(driver.ledger), member)
          }),
        ),
      ),
    ])
  }
  use origin <- result.try(transfers.identity(driver.home) |> retried)
  relays.call_json(
    relay,
    "POST",
    imports(driver.id) <> "/family",
    json.object([
      #("origin", json.string(origin)),
      #("host", json.string(forwarding.hostname())),
      #("stubs", json.array(found, stub)),
    ])
      |> json.to_string,
    decode.field("recorded", decode.int, decode.success),
  )
  |> result.replace(Nil)
}

/// Keeps a collect call open to `target` while sessions here are related to
/// sessions moved there.
fn collect(ledger: store.Store, target: String) -> Nil {
  forwarding.collect_from(ledger, target, fn() { related(ledger, target) })
}

/// Whether a session here, not moved itself, is family of a session moved
/// to `target` or wrote to one.
fn related(ledger: store.Store, target: String) -> Bool {
  store.read(
    ledger,
    "SELECT 1 FROM moves m,json_each(m.sessions) s WHERE m.target=?1 AND m.state IN ("
      <> quoted_list([Checklist, Active])
      <> ") AND (EXISTS(SELECT 1 FROM session_family f JOIN sessions o ON o.id=f.parent WHERE f.session=s.value AND o.moved IS NULL AND f.parent NOT IN (SELECT value FROM json_each(m.sessions))) OR EXISTS(SELECT 1 FROM session_family f JOIN sessions o ON o.id=f.session WHERE f.parent=s.value AND o.moved IS NULL AND f.session NOT IN (SELECT value FROM json_each(m.sessions))) OR EXISTS(SELECT 1 FROM mail l JOIN sessions o ON o.id=l.sender WHERE l.recipient=s.value AND o.moved IS NULL AND l.sender NOT IN (SELECT value FROM json_each(m.sessions)))) LIMIT 1",
    [sqlight.text(target)],
    decode.field(0, decode.int, decode.success),
  )
  == Ok([1])
}

/// The activation body for an import not started yet: what each session
/// runs on there and the profile switches, once the target says every
/// session can run; a session that can't fails the move, naming it.
fn checked_profiles(
  driver: Driver,
  move: Move,
  relay: relays.Relay,
) -> Result(String, relays.Trouble) {
  use sessions <- result.try(sessions(driver.ledger, driver.id) |> retried)
  use runs <- result.try(runs_there(
    driver.ledger,
    driver.home,
    relay,
    relays.target_host(move.target),
    sessions,
    move.profiles,
    relays.call_ms,
  ))
  use _ <- result.try(case list.find(runs, fn(run) { !run.ok }) {
    Ok(run) ->
      Error(
        relays.Refused(Refusal(
          "profile_unavailable",
          run.name
            <> " ("
            <> run.session
            <> "): "
            <> option.unwrap(run.reason, "it can't run there"),
        )),
      )
    Error(_) -> Ok(Nil)
  })
  json.object([
    #(
      "sessions",
      json.array(runs, fn(run) {
        want_json(#(run.session, run.profile, run.model))
      }),
    ),
    #(
      "profiles",
      json.object(
        list.map(move.profiles, fn(pair) { #(pair.0, json.string(pair.1)) }),
      ),
    ),
  ])
  |> json.to_string
  |> Ok
}

/// A binding with its url on the target, read from the owner's route there;
/// none when the target has no such route or no url for it.
fn located(relay: relays.Relay, binding: Binding) -> Binding {
  case binding.found.locate {
    Some(path) -> {
      let new_url =
        relays.call_json(
          relay,
          "GET",
          path,
          "",
          decode.field(
            "delivery_url",
            decode.optional(decode.string),
            decode.success,
          ),
        )
        |> result.unwrap(None)
      Binding(..binding, found: transfer.Binding(..binding.found, new_url:))
    }
    None -> binding
  }
}

/// Polls the target's import until it is active.
fn settled(
  driver: Driver,
  relay: relays.Relay,
) -> Result(Status, relays.Trouble) {
  use status <- result.try(relays.call_json(
    relay,
    "GET",
    imports(driver.id),
    "",
    import_status(),
  ))
  case status.state, status.error {
    transfers.Active, _ -> Ok(status)
    _, Some(error) ->
      Error(relays.Flaky("the target's import stopped: " <> error.detail))
    transfers.Importing, None
    | transfers.Installing, None
    | transfers.Ready, None
    -> {
      albedo_clock.sleep(poll_ms)
      settled(driver, relay)
    }
    state, None ->
      Error(
        relays.Refused(Refusal(
          "transfer_state",
          "the target's import is " <> transfers.state_name(state),
        )),
      )
  }
}

/// A target's import as `GET /transfers/{id}/import` answers it.
type Status {
  Status(
    state: transfers.TransferState,
    bytes: Int,
    received: List(Int),
    session: Option(String),
    home: Option(String),
    lost: List(String),
    error: Option(Refusal),
  )
}

fn import_state() -> decode.Decoder(transfers.TransferState) {
  use name <- decode.then(decode.string)
  case transfers.parse_state(name) {
    Ok(state) -> decode.success(state)
    Error(Nil) -> decode.failure(transfers.Staging, "import state")
  }
}

fn import_status() -> decode.Decoder(Status) {
  use state <- decode.field("state", import_state())
  use bytes <- decode.optional_field("bytes", 0, decode.int)
  use received <- decode.optional_field("received", [], decode.list(decode.int))
  use session <- decode.optional_field(
    "session_id",
    None,
    decode.optional(decode.string),
  )
  use home <- decode.optional_field(
    "home",
    None,
    decode.optional(decode.string),
  )
  use lost <- decode.optional_field("lost", [], decode.list(decode.string))
  use error <- decode.optional_field(
    "error",
    None,
    decode.optional({
      use code <- decode.field("code", decode.string)
      use detail <- decode.field("detail", decode.string)
      decode.success(Refusal(code, detail))
    }),
  )
  decode.success(Status(state, bytes, received, session, home, lost, error))
}

fn imports(id: String) -> String {
  "/transfers/" <> id <> "/import"
}

fn set_state(driver: Driver, state: MoveState) -> Result(Step, relays.Trouble) {
  store.write(
    driver.ledger,
    "UPDATE moves SET state=?,reason=NULL,updated_at=? WHERE id=?",
    [
      sqlight.text(move_state_name(state)),
      sqlight.int(albedo_clock.system_ms()),
      sqlight.text(driver.id),
    ],
  )
  |> retried
  |> result.replace(Next)
}

fn note(driver: Driver, reason: Option(String)) -> Result(Nil, String) {
  store.write(
    driver.ledger,
    "UPDATE moves SET reason=?,updated_at=? WHERE id=?",
    [
      sqlight.nullable(sqlight.text, reason),
      sqlight.int(albedo_clock.system_ms()),
      sqlight.text(driver.id),
    ],
  )
}

fn fail(driver: Driver, refusal: Refusal) -> Result(Nil, String) {
  store.write(
    driver.ledger,
    "UPDATE moves SET state="
      <> quoted(Failed)
      <> ",reason=NULL,error_code=?,error_detail=?,updated_at=? WHERE id=?",
    [
      sqlight.text(refusal.code),
      sqlight.text(refusal.detail),
      sqlight.int(albedo_clock.system_ms()),
      sqlight.text(driver.id),
    ],
  )
}

/// A ledger write that failed here is tried again, like a dropped target.
fn retried(outcome: Result(a, String)) -> Result(a, relays.Trouble) {
  result.map_error(outcome, fn(reason) { relays.Flaky("storage: " <> reason) })
}

fn storage(outcome: Result(a, String)) -> Result(a, Refusal) {
  result.map_error(outcome, Refusal("storage", _))
}

// ---- the checklist ----------------------------------------------------------
//
// Once the target is live the move waits at `checklist`, the sessions here
// still live, until `finish` disarms what would still act for them here,
// reports what they ran since their export so the target skips it, and marks
// them moved. Anything that reaches a moved session after that is refused
// once with a note in its transcript (`tell_refused`) and then quietly.

/// The sessions a move carries, recorded as it began exporting.
fn sessions(ledger: store.Store, id: String) -> Result(List(String), String) {
  use rows <- result.try(store.read(
    ledger,
    "SELECT sessions FROM moves WHERE id=?",
    [sqlight.text(id)],
    decode.field(0, decode.string, decode.success),
  ))
  case rows {
    [text, ..] ->
      json.parse(text, decode.list(decode.string))
      |> result.replace_error("the move's sessions do not parse")
    [] -> Error("no such move here")
  }
}

/// What would still act here for `sessions`, as each owner lists it.
fn armed(
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  sessions: List(String),
) -> Result(List(Binding), String) {
  list.try_map(adapters, fn(adapter) {
    adapter.bindings(transfer.BindingsContext(
      sessions,
      webhook_intake.url,
      extension.unscoped(ledger),
    ))
    |> absent
    |> result.map(list.map(_, Binding(adapter.name, _, Pending, None)))
  })
  |> result.map(list.flatten)
}

/// An extension that was never enabled here has no table: nothing of it.
fn absent(found: Result(List(a), String)) -> Result(List(a), String) {
  case found {
    Error(reason) ->
      case store.missing_table(reason) {
        True -> Ok([])
        False -> Error(reason)
      }
    found -> found
  }
}

const finish_ssh_ms = 10_000

const finish_relay_ms = 10_000

/// Disarms the move's bindings, reports what its sessions ran since their
/// export to the target and marks them moved. A step that fails keeps the
/// move at its checklist with the error, for a repeat to go on from there;
/// a move already active answers as it is.
pub fn finish(
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  id: String,
) -> Result(Move, Refusal) {
  finish_with(ledger, adapters, id, relays.connect)
}

/// `finish`, reaching the target through `connect`.
pub fn finish_with(
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  id: String,
  connect: relays.Connector,
) -> Result(Move, Refusal) {
  use move <- result.try(read(ledger, id))
  case move.state {
    Active -> Ok(move)
    Checklist -> {
      let outcome = case finished(ledger, adapters, move, connect) {
        Ok(_) -> Ok(Nil)
        Error(refusal) ->
          store.write(
            ledger,
            "UPDATE moves SET error_code=?,error_detail=?,updated_at=? WHERE id=? AND state="
              <> quoted(Checklist),
            [
              sqlight.text(refusal.code),
              sqlight.text(refusal.detail),
              sqlight.int(albedo_clock.system_ms()),
              sqlight.text(id),
            ],
          )
      }
      use _ <- result.try(outcome |> storage)
      read(ledger, id)
    }
    state ->
      Error(Refusal(
        "transfer_state",
        "the move is "
          <> move_state_name(state)
          <> "; it finishes from its checklist",
      ))
  }
}

fn finished(
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  move: Move,
  connect: relays.Connector,
) -> Result(Nil, Refusal) {
  use sessions <- result.try(sessions(ledger, move.id) |> storage)
  // Listed again: anything armed since the checklist was read goes too.
  use now <- result.try(armed(ledger, adapters, sessions) |> storage)
  let listed =
    list.append(
      move.bindings,
      list.filter(now, fn(binding) {
        !list.any(move.bindings, fn(known) {
          known.found.kind == binding.found.kind
          && known.found.id == binding.found.id
        })
      }),
    )
  let bindings = list.map(listed, disarm(ledger, adapters, _))
  use _ <- result.try(
    store.write(ledger, "UPDATE moves SET bindings=?,updated_at=? WHERE id=?", [
      sqlight.text(stored_bindings(bindings)),
      sqlight.int(albedo_clock.system_ms()),
      sqlight.text(move.id),
    ])
    |> storage,
  )
  let failed =
    list.filter(bindings, fn(binding) { binding.status == DisarmFailed })
  use <- bool.guard(
    failed != [],
    Error(Refusal(
      "disarm_failed",
      int.to_string(list.length(failed))
        <> " of "
        <> int.to_string(list.length(bindings))
        <> " could not be disarmed; finish again to retry",
    )),
  )
  use _ <- result.try(report(ledger, adapters, move, sessions, connect))
  use moved <- result.map(mark_moved(ledger, move, sessions) |> storage)
  // The live actors of these sessions refuse new input from now on.
  list.each(sessions, fn(session) {
    registry.call_with(watchers(), session, moved, missing: Nil, crashed: Nil)
  })
}

/// Disarms one binding through its owner; one already disarmed stays so.
fn disarm(
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  binding: Binding,
) -> Binding {
  let outcome = case binding.status {
    Disarmed -> Ok(Nil)
    _ ->
      case list.find(adapters, fn(adapter) { adapter.name == binding.owner }) {
        Ok(adapter) -> adapter.disarm(extension.unscoped(ledger), binding.found)
        Error(_) -> Error("no extension " <> binding.owner <> " here")
      }
  }
  case outcome {
    Ok(_) -> Binding(..binding, status: Disarmed, error: None)
    Error(reason) ->
      Binding(..binding, status: DisarmFailed, error: Some(reason))
  }
}

/// Tells the target what the sessions ran here after their export, so it
/// skips those; nothing to tell needs no connection.
fn report(
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  move: Move,
  sessions: List(String),
  connect: relays.Connector,
) -> Result(Nil, Refusal) {
  use found <- result.try(
    occurrences(ledger, adapters, move.id, sessions) |> storage,
  )
  use <- bool.guard(found == [], Ok(Nil))
  let unreachable = fn(why) {
    Refusal("target_unreachable", why <> "; finish again once it is back")
  }
  use #(ssh_target, parsed) <- result.try(relays.remote(move.target))
  let host = relays.host_name(parsed)
  use relay <- result.try(
    connect(ssh_target, host, finish_ssh_ms, finish_relay_ms, relays.unobserved)
    |> result.map_error(fn(trouble) {
      case trouble {
        relays.Transport(why) | relays.Flaky(why) -> unreachable(why)
        relays.Refused(refusal) -> refusal
      }
    }),
  )
  let body =
    json.object([
      #(
        "occurrences",
        json.array(list.take(found, 10_000), fn(occurrence) {
          json.object([
            #("kind", json.string(transfer.kind_name(occurrence.kind))),
            #("origin", json.string(occurrence.origin)),
            #("key", json.string(occurrence.key)),
            #("detail", json.nullable(occurrence.detail, json.string)),
          ])
        }),
      ),
    ])
    |> json.to_string
  let sent =
    relays.call_json(
      relay,
      "POST",
      imports(move.id) <> "/occurrences",
      body,
      decode.field("recorded", decode.int, decode.success),
    )
  relays.close(relay)
  case sent {
    Ok(_) -> Ok(Nil)
    Error(relays.Refused(refusal)) -> Error(refusal)
    Error(relays.Transport(why)) | Error(relays.Flaky(why)) ->
      Error(unreachable(why))
  }
}

/// What the sessions ran here from their export on: schedules as they fired,
/// event letters, and what each owner reports.
fn occurrences(
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  id: String,
  sessions: List(String),
) -> Result(List(Occurrence), String) {
  use since <- result.try(store.read(
    ledger,
    "SELECT coalesce(since,created_at) FROM moves WHERE id=?",
    [sqlight.text(id)],
    decode.field(0, decode.int, decode.success),
  ))
  let since = list.first(since) |> result.unwrap(0)
  use fired <- result.try(
    store.read(
      ledger,
      "SELECT origin,key FROM move_occurrences WHERE move=? AND kind='"
        <> transfer.kind_name(transfer.Schedule)
        <> "'",
      [sqlight.text(id)],
      {
        use origin <- decode.field(0, decode.string)
        use key <- decode.field(1, decode.string)
        decode.success(Occurrence(transfer.schedule, origin, key, None))
      },
    ),
  )
  use owned <- result.try(
    list.try_map(adapters, fn(adapter) {
      adapter.occurrences(extension.unscoped(ledger), sessions, since) |> absent
    }),
  )
  use letters <- result.try(store.read(
    ledger,
    "SELECT id FROM mail WHERE kind='event' AND created_at>=? AND recipient IN (SELECT value FROM json_each(?))",
    [
      sqlight.int(since),
      sqlight.text(json.to_string(json.array(sessions, json.string))),
    ],
    decode.field(0, decode.string, decode.success),
  ))
  Ok(
    list.flatten([
      fired,
      list.map(letters, Occurrence(transfer.letter, "", _, None)),
      ..owned
    ]),
  )
}

/// Marks every session the move carried moved and the move active; returns
/// the record they now answer with.
fn mark_moved(
  ledger: store.Store,
  move: Move,
  sessions: List(String),
) -> Result(Moved, String) {
  let now = albedo_clock.system_ms()
  let moved = Moved(relays.target_host(move.target), move.target, move.id, now)
  let record =
    json.object([
      #("host", json.string(moved.host)),
      #("workspace", json.string(moved.workspace)),
      #("transfer_id", json.string(moved.transfer_id)),
      #("at", json.int(now)),
    ])
    |> json.to_string
  store.query(ledger, fn(db) {
    use <- store.transaction(db)
    use _ <- result.try(
      list.try_each(sessions, fn(session) {
        store.run(db, "UPDATE sessions SET moved=? WHERE id=?", [
          sqlight.text(record),
          sqlight.text(session),
        ])
      }),
    )
    store.run(
      db,
      "UPDATE moves SET state="
        <> quoted(Active)
        <> ",reason=NULL,error_code=NULL,error_detail=NULL,updated_at=? WHERE id=?",
      [sqlight.int(now), sqlight.text(move.id)],
    )
  })
  |> result.replace(moved)
}

/// Called by a session actor as it starts, before it reads `moved`: `tell`
/// hands it the record once a move of it finishes while it is live.
pub fn watch(session: String, tell: fn(Moved) -> Nil) -> Nil {
  registry.register(watchers(), session, tell)
}

pub fn unwatch(session: String) -> Nil {
  registry.forget(watchers(), session)
}

/// The table `albedo_session_moves`, from session id to the closure its live
/// actor registered.
fn watchers() -> Registry(String, fn(Moved) -> Nil) {
  registry.new(atom.create("albedo_session_moves"))
}

/// Calls `path` with the JSON `body` on the daemon `session` moved to,
/// through a relay of its own, and answers what it said; None while the
/// session lives here.
pub fn ask_moved(
  ledger: store.Store,
  session: String,
  path: String,
  body: String,
) -> Result(Option(dynamic.Dynamic), String) {
  use record <- result.try(moved(ledger, session))
  case record {
    None -> Ok(None)
    Some(record) -> {
      use relay <- result.try(
        relays.reach(record.workspace, ssh.boot_wait_ms, relay_open_ms)
        |> result.map_error(relays.describe),
      )
      let answer = relays.call_json(relay, "POST", path, body, decode.dynamic)
      relays.close(relay)
      answer |> result.map(Some) |> result.map_error(relays.describe)
    }
  }
}

/// Records that `session` ran schedule `job` due at `due` (seconds) while a
/// move of it is under way, for finish to report.
pub fn ran_schedule(
  ledger: store.Store,
  session: String,
  job: Int,
  due: Int,
) -> Nil {
  let recorded =
    store.write(
      ledger,
      "INSERT OR IGNORE INTO move_occurrences(move,kind,origin,key) SELECT m.id,'"
        <> transfer.kind_name(transfer.Schedule)
        <> "',?,? FROM moves m,json_each(m.sessions) s WHERE s.value=? AND m.state IN ("
        <> quoted_list([Exporting, Copying, Activating, Checklist])
        <> ")",
      [
        sqlight.text(int.to_string(job)),
        sqlight.text(int.to_string(due)),
        sqlight.text(session),
      ],
    )
  case recorded {
    Ok(_) -> Nil
    Error(reason) ->
      io.println_error("moves: schedule not recorded: " <> reason)
  }
}

/// Something that reached a moved session here: the owner that brought it
/// disarms it, and the session is told the first time.
pub fn refuse(
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  arrival: transfer.Arrival,
) -> Nil {
  let first =
    list.find_map(adapters, fn(adapter) {
      case adapter.refuse(extension.unscoped(ledger), arrival) {
        Ok(Some(what)) -> Ok(what)
        _ -> Error(Nil)
      }
    })
  case first {
    Ok(what) -> tell_refused(ledger, arrival.session, what)
    Error(_) -> Nil
  }
}

/// A letter a moved session refused: settled here so it is not offered
/// again. A letter from a session here is forwarded to where it moved; one
/// from another agent that can't be goes back to its sender saying where the
/// session is now; any other goes to `refuse`.
pub fn refuse_letter(
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  letter: mail_value.Letter,
  reason: String,
) -> Nil {
  // A letter from a session here goes on to where the recipient moved.
  let forwarded = forwarding.forward(ledger, letter)
  let _ =
    store.write(
      ledger,
      "UPDATE mail SET delivered_at=?,last_error=? WHERE id=? AND delivered_at IS NULL",
      [
        sqlight.int(albedo_clock.system_ms()),
        sqlight.nullable(sqlight.text, case forwarded {
          True -> None
          False -> Some(reason)
        }),
        sqlight.text(letter.id),
      ],
    )
  case forwarded, letter.kind {
    True, _ -> Nil
    False, mail_value.Task
    | False, mail_value.RequestLetter
    | False, mail_value.Message
    | False, mail_value.Answer(_)
    | False, mail_value.Stopped(..)
    -> bounce(ledger, letter)
    False, _kind ->
      refuse(
        ledger,
        adapters,
        transfer.Arrival(transfer.Letter, letter.id, letter.recipient),
      )
  }
}

/// Writes back to the sender of a refused letter, from the moved session,
/// where to send it instead. Written after the refusal settled, it is the
/// reply an open request waits for. A sender that moved too is not written
/// to, so two moved sessions do not bounce letters between them.
fn bounce(ledger: store.Store, letter: mail_value.Letter) -> Nil {
  case letter.sender, moved(ledger, letter.recipient) {
    Some(sender), Ok(Some(record)) ->
      case moved(ledger, sender) {
        Ok(None) -> write_back(ledger, letter, sender, record)
        _ -> Nil
      }
    _, _ -> Nil
  }
}

fn write_back(
  ledger: store.Store,
  letter: mail_value.Letter,
  sender: String,
  record: Moved,
) -> Nil {
  let name = family.name_of(storage.host(ledger), letter.recipient)
  let body =
    "not delivered: "
    <> name
    <> " moved to "
    <> record.host
    <> " ("
    <> letter.recipient
    <> "); resend there"
  let from = Some(letter.recipient)
  case
    mail.post(
      ledger,
      mail.new_id(),
      sender,
      from,
      name,
      mail_value.Message,
      body,
    )
  {
    Ok(_) -> Nil
    Error(reason) ->
      io.println_error(
        "moves: refused letter not answered to " <> sender <> ": " <> reason,
      )
  }
}

/// Leaves a note in a moved session's transcript that `what` reached it here
/// and did not run.
pub fn tell_refused(ledger: store.Store, session: String, what: String) -> Nil {
  case moved(ledger, session) {
    Ok(Some(record)) -> {
      let text =
        what
        <> " arrived after this session moved to "
        <> record.host
        <> " ("
        <> record.workspace
        <> "). It did not run here, and this daemon refuses it from now on; the session goes on there."
      // The session runs nothing here any more: the note is attached to its
      // transcript at once, for whoever reads it.
      case
        mail.post_input(
          ledger,
          input.Input(
            ..input.note(session, "moved", text, text),
            delivery: mail_value.Attach,
          ),
        )
      {
        Ok(_) -> Nil
        Error(refused) ->
          io.println_error(
            "moves: note for "
            <> session
            <> " not recorded: "
            <> input.refused_text(refused),
          )
      }
    }
    _ -> Nil
  }
}

/// What a sender posting to a moved session's hook is told.
pub fn hook_gone(
  ledger: store.Store,
  session: String,
  url: Option(String),
) -> String {
  let host = case moved(ledger, session) {
    Ok(Some(record)) -> record.host
    _ -> "another daemon"
  }
  case url {
    Some(url) ->
      "this hook's session moved to " <> host <> "; send deliveries to " <> url
    None ->
      "this hook's session moved to "
      <> host
      <> ", which has no url for this hook; ask its owner for one there"
  }
}

/// True for the first live process to claim a move. It holds the claim until
/// it exits.
fn claim(id: String) -> Bool {
  register_name(AlbedoMove(id), process.self())
  == atom.to_dynamic(atom.create("yes"))
}

/// A move's global claim, `{albedo_move, Id}`.
type MoveClaim {
  AlbedoMove(id: String)
}

/// `global` has no Gleam library. This answers `yes` or `no`.
@external(erlang, "global", "register_name")
fn register_name(name: MoveClaim, pid: process.Pid) -> dynamic.Dynamic
