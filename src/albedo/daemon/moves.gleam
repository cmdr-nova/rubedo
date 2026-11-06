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

import albedo/clock
import albedo/daemon/family
import albedo/daemon/http_api
import albedo/daemon/mail
import albedo/daemon/note
import albedo/daemon/session_notes
import albedo/daemon/store
import albedo/daemon/transfers.{type Refusal, Refusal}
import albedo/harness/location
import albedo/harness/ssh
import albedo/transfer.{type Occurrence, Occurrence}
import gleam/bit_array
import gleam/bool
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import gleam/uri
import sqlight

/// A move as `GET /transfers/{id}` answers it. `reason` says why a move is
/// waiting (a turn still running, the target out of reach).
pub type Move {
  Move(
    id: String,
    session: String,
    target: String,
    state: String,
    reason: Option(String),
    error: Option(Refusal),
    bytes_done: Int,
    bytes_total: Int,
    target_session: Option(String),
    target_home: Option(String),
    lost: List(String),
    bindings: List(Binding),
  )
}

/// Something an owner (`transfer.Adapter.bindings`) armed here that would
/// still act for a moved session, which finish disarms. `status` is pending,
/// disarmed or failed, with `error` saying why.
pub type Binding {
  Binding(
    owner: String,
    found: transfer.Binding,
    status: String,
    error: Option(String),
  )
}

/// What a session's representation says once it has moved.
pub type Moved {
  Moved(host: String, workspace: String, transfer_id: String, at: Int)
}

/// Whether a move to `target` could start now, and the daemon found there.
pub type Preflight {
  Preflight(
    available: Bool,
    reason: Option(String),
    host: String,
    protocol: Option(Int),
    home: Option(String),
    sessions: List(String),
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
      "SELECT m.id,m.target FROM moves m,json_each(m.sessions) s WHERE m.state='checklist' AND s.value=?",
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
          #("at", json.string(http_api.timestamp(record.at))),
        ])
      }),
    ),
    #(
      "move_pending",
      json.nullable(pending, fn(pending) {
        json.object([
          #("transfer_id", json.string(pending.0)),
          #("host", json.string(target_host(pending.1))),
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
      "SELECT id,session,target,state,reason,error_code,error_detail,bytes_done,bytes_total,target_session,target_home,lost,bindings FROM moves WHERE id=?",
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

fn move_row() -> decode.Decoder(Move) {
  use id <- decode.field(0, decode.string)
  use session <- decode.field(1, decode.string)
  use target <- decode.field(2, decode.string)
  use state <- decode.field(3, decode.string)
  use reason <- decode.field(4, decode.optional(decode.string))
  use code <- decode.field(5, decode.optional(decode.string))
  use detail <- decode.field(6, decode.optional(decode.string))
  use bytes_done <- decode.field(7, decode.int)
  use bytes_total <- decode.field(8, decode.int)
  use target_session <- decode.field(9, decode.optional(decode.string))
  use target_home <- decode.field(10, decode.optional(decode.string))
  use lost <- decode.field(11, decode.string)
  use bindings <- decode.field(12, decode.string)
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
  ))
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
  use error <- decode.field("error", decode.optional(decode.string))
  let found =
    transfer.Binding(kind, id, session, label, detail, old_url, new_url, locate)
  decode.success(Binding(owner, found, status, error))
}

/// A binding as the API shows it; the ledger also keeps its owner, session
/// and route on the target.
fn binding_fields(binding: Binding) -> List(#(String, json.Json)) {
  let found = binding.found
  [
    #("kind", json.string(found.kind)),
    #("id", json.string(found.id)),
    #("label", json.string(found.label)),
    #("detail", json.string(found.detail)),
    #("old_url", json.nullable(found.old_url, json.string)),
    #("new_url", json.nullable(found.new_url, json.string)),
    #("status", json.string(binding.status)),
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
    #("state", json.string(move.state)),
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
/// A repeat of the same move answers it as it stands.
pub fn start(
  home: String,
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  id: String,
  session: String,
  target: String,
) -> Result(Move, Refusal) {
  use _ <- result.try(transfers.valid_id(id))
  use #(_, path) <- result.try(remote(target))
  let target = location.to_string(path)
  use prior <- result.try(case read(ledger, id) {
    Ok(move) -> Ok(Some(move))
    Error(Refusal("transfer_not_found", _)) -> Ok(None)
    Error(refusal) -> Error(refusal)
  })
  case prior {
    Some(move) if move.session == session && move.target == target -> {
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
          "SELECT id FROM moves WHERE session=? AND state NOT IN ('active','failed')",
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
      let now = clock.system_ms()
      use _ <- result.try(
        store.write(
          ledger,
          "INSERT INTO moves(id,session,target,state,created_at,updated_at) VALUES(?,?,?,'checking',?,?)",
          [
            sqlight.text(id),
            sqlight.text(session),
            sqlight.text(target),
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
    "SELECT id FROM moves WHERE state NOT IN ('checklist','active','failed')",
    [],
    decode.field(0, decode.string, decode.success),
  ))
  list.each(unfinished, launch(home, ledger, adapters, _))
  Ok(Nil)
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

/// `host:/abs` as a remote location: the ssh target and the location.
fn remote(target: String) -> Result(#(String, location.Location), Refusal) {
  let invalid = Refusal("invalid_request", "target must be host:/absolute/path")
  use parsed <- result.try(
    location.parse(target) |> result.map_error(Refusal("invalid_request", _)),
  )
  case parsed, location.ssh_target(parsed) {
    location.Remote(..), Ok(ssh_target) -> Ok(#(ssh_target, parsed))
    _, _ -> Error(invalid)
  }
}

/// The host of a move's `host:/abs` target.
fn target_host(target: String) -> String {
  remote(target)
  |> result.map(fn(found) { host_name(found.1) })
  |> result.unwrap(target)
}

fn host_name(target: location.Location) -> String {
  case target {
    location.Remote(_, host, _) -> host
    location.Local(path) -> path
  }
}

// ---- preflight --------------------------------------------------------------

const preflight_ssh_ms = 5000

const preflight_relay_ms = 2500

/// Whether `session` could move to `target` now, answered within about ten
/// seconds: the session's scope at rest, the target's daemon reachable over
/// ssh, and its transfer protocol this daemon's.
pub fn preflight(
  ledger: store.Store,
  session: String,
  target: String,
) -> Result(Preflight, Refusal) {
  use #(ssh_target, parsed) <- result.try(remote(target))
  let host = host_name(parsed)
  let unavailable = fn(reason, protocol, home, sessions) {
    Ok(Preflight(False, Some(reason), host, protocol, home, sessions))
  }
  use moved <- result.try(moved(ledger, session) |> storage)
  use scope <- result.try(
    case store.snapshot(ledger, transfers.scope(_, session)) {
      Ok(#(_, _, sessions)) -> Ok(Ok(sessions))
      Error(Refusal("session_busy", detail)) -> Ok(Error(detail))
      Error(refusal) -> Error(refusal)
    },
  )
  case moved, scope {
    Some(record), _ -> unavailable(refusal(record).detail, None, None, [])
    None, Error(busy) -> unavailable(busy, None, None, [])
    None, Ok(sessions) ->
      case
        connect(
          ssh_target,
          host,
          preflight_ssh_ms,
          preflight_relay_ms,
          unobserved,
        )
      {
        Error(Transport(why)) | Error(Flaky(why)) ->
          unavailable(why, None, None, sessions)
        Error(Refused(refusal)) ->
          unavailable(refusal.detail, None, None, sessions)
        Ok(relay) -> {
          let found = target_protocol(relay, preflight_relay_ms)
          close(relay.port)
          let home = Some(relay.home)
          case found {
            Ok(theirs) ->
              case compatible(host, theirs) {
                Ok(_) ->
                  Ok(Preflight(True, None, host, Some(theirs), home, sessions))
                Error(refusal) ->
                  unavailable(refusal.detail, Some(theirs), home, sessions)
              }
            Error(Refused(refusal)) ->
              unavailable(refusal.detail, None, home, sessions)
            Error(Transport(why)) | Error(Flaky(why)) ->
              unavailable(why, None, home, sessions)
          }
        }
      }
  }
}

// ---- the relay --------------------------------------------------------------

type Port

type Relay {
  Relay(port: Port, home: String)
}

/// Why a step did not finish: the target out of reach (tried again for as
/// long as it takes), a step that failed in a way a retry may fix (tried a
/// few times), or a refusal that ends the move.
type Trouble {
  Transport(String)
  Flaky(String)
  Refused(Refusal)
}

const call_ms = 120_000

/// The `waiting` of a connect nobody watches.
fn unobserved(_reason: String) -> Nil {
  Nil
}

/// The relay to the daemon on `host`, telling `waiting` what it waits on
/// before each step. A host that can't run albedo's python is refused; one
/// out of reach or needing a sign-in is tried again.
fn connect(
  ssh_target: String,
  host: String,
  ssh_ms: Int,
  relay_ms: Int,
  waiting: fn(String) -> Nil,
) -> Result(Relay, Trouble) {
  waiting("connecting to " <> host <> " over ssh")
  use found <- result.try(
    ssh.ready(ssh_target, ssh_ms)
    |> result.map_error(fn(failure) {
      case failure {
        ssh.Unsupported(_) ->
          Refused(Refusal("host_unsupported", ssh.describe(host, failure)))
        _ -> Transport(ssh.describe(host, failure))
      }
    }),
  )
  let commands = found.commands
  waiting("starting the relay to the albedo daemon on " <> host)
  use #(port, hello) <- result.try(
    open(commands.argv, commands.relay, commands.auth_sock, relay_ms)
    |> result.map_error(fn(why) {
      Transport("can't reach the albedo daemon on " <> host <> ": " <> why)
    }),
  )
  let greeting = {
    use error <- decode.optional_field(
      "error",
      None,
      decode.optional(decode.string),
    )
    use home <- decode.optional_field(
      "home",
      None,
      decode.optional(decode.string),
    )
    decode.success(#(error, home))
  }
  case
    bit_array.to_string(hello)
    |> result.try(fn(text) {
      json.parse(text, greeting) |> result.replace_error(Nil)
    })
  {
    Ok(#(None, Some(home))) -> Ok(Relay(port, home))
    Ok(#(Some(error), _)) -> {
      close(port)
      Error(Transport("no albedo daemon on " <> host <> ": " <> error))
    }
    _ -> {
      close(port)
      Error(Transport("the relay on " <> host <> " answered badly"))
    }
  }
}

/// One HTTP call on the target: its status and body.
fn call(
  relay: Relay,
  method: String,
  path: String,
  content_type: String,
  body: BitArray,
  timeout_ms: Int,
) -> Result(#(Int, BitArray), Trouble) {
  let header =
    json.object([
      #("method", json.string(method)),
      #("path", json.string(path)),
      #("content_type", json.string(content_type)),
    ])
    |> json.to_string
    |> bit_array.from_string
  use #(answer, bytes) <- result.try(
    relay_call(relay.port, header, body, timeout_ms)
    |> result.map_error(Transport),
  )
  let decoder = {
    use status <- decode.optional_field("status", 0, decode.int)
    use error <- decode.optional_field("error", "", decode.string)
    decode.success(#(status, error))
  }
  case
    bit_array.to_string(answer)
    |> result.try(fn(text) {
      json.parse(text, decoder) |> result.replace_error(Nil)
    })
  {
    Ok(#(status, _)) if status > 0 -> Ok(#(status, bytes))
    Ok(#(_, error)) -> Error(Transport(error))
    Error(_) -> Error(Transport("the relay answered badly"))
  }
}

/// A call answering JSON: decoded on 2xx, a refusal on 4xx, and a 5xx (the
/// target stopping, its storage busy) is tried again.
fn call_json(
  relay: Relay,
  method: String,
  path: String,
  body: String,
  decoder: decode.Decoder(a),
) -> Result(a, Trouble) {
  let content_type = case body {
    "" -> ""
    _ -> "application/json"
  }
  use answer <- result.try(call(
    relay,
    method,
    path,
    content_type,
    bit_array.from_string(body),
    call_ms,
  ))
  answered(answer, decoder)
}

fn answered(
  answer: #(Int, BitArray),
  decoder: decode.Decoder(a),
) -> Result(a, Trouble) {
  let #(status, bytes) = answer
  let text = bit_array.to_string(bytes) |> result.unwrap("")
  case status >= 200 && status < 300 {
    True ->
      json.parse(text, decoder)
      |> result.replace_error(Flaky("the target answered badly"))
    False -> {
      let problem = {
        use code <- decode.optional_field("code", "target_error", decode.string)
        use detail <- decode.optional_field("detail", text, decode.string)
        decode.success(Refusal(code, detail))
      }
      let refusal =
        json.parse(text, problem)
        |> result.unwrap(Refusal("target_error", text))
      case status >= 500 {
        True -> Error(Flaky("the target failed: " <> refusal.detail))
        False -> Error(Refused(refusal))
      }
    }
  }
}

/// The transfer protocol the target's daemon speaks; 0 for a daemon from
/// before moves, which has no such route.
fn target_protocol(relay: Relay, timeout_ms: Int) -> Result(Int, Trouble) {
  use answer <- result.try(call(
    relay,
    "GET",
    "/transfers/protocol",
    "",
    <<>>,
    timeout_ms,
  ))
  case answer.0 {
    404 -> Ok(0)
    _ -> answered(answer, decode.field("protocol", decode.int, decode.success))
  }
}

/// Refuses a target whose protocol is not this daemon's, naming both and
/// which side to update.
fn compatible(host: String, theirs: Int) -> Result(Nil, Refusal) {
  let ours = transfer.protocol
  let refuse = fn(side) {
    Error(Refusal(
      "transfer_protocol",
      host
        <> " runs transfer protocol "
        <> int.to_string(theirs)
        <> ", this daemon "
        <> int.to_string(ours)
        <> "; update albedo on "
        <> side,
    ))
  }
  case int.compare(theirs, ours) {
    order.Eq -> Ok(Nil)
    order.Lt -> refuse(host)
    order.Gt -> refuse("this machine")
  }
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

const backoff_limit_ms = 30_000

const flaky_limit = 5

const relay_open_ms = 30_000

fn drive(driver: Driver, relay: Option(Relay), attempts: Attempts) -> Nil {
  case read(driver.ledger, driver.id) {
    Ok(Move(state: "checking", ..) as move)
    | Ok(Move(state: "exporting", ..) as move)
    | Ok(Move(state: "copying", ..) as move)
    | Ok(Move(state: "activating", ..) as move) -> {
      let stepped = {
        use relay <- result.try(case relay {
          Some(relay) -> Ok(relay)
          None -> reach(driver, move)
        })
        advance(driver, move, relay)
        |> result.map(fn(step) { #(relay, step) })
        |> result.map_error(fn(trouble) {
          close(relay.port)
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
          clock.sleep(settle_ms)
          drive(driver, Some(relay), attempts)
        }
        Error(Refused(refusal)) -> {
          let _ = fail(driver, refusal)
          Nil
        }
        Error(Flaky(why)) if attempts.flaky + 1 >= flaky_limit -> {
          let _ = fail(driver, Refusal("move_failed", why))
          Nil
        }
        Error(Flaky(why)) -> {
          let _ = note(driver, Some(why <> "; trying again"))
          clock.sleep(backoff(attempts.flaky))
          drive(driver, None, Attempts(..attempts, flaky: attempts.flaky + 1))
        }
        Error(Transport(why)) -> {
          let _ = note(driver, Some(why <> "; trying again"))
          clock.sleep(backoff(attempts.transport))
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
        Some(relay) -> close(relay.port)
        None -> Nil
      }
  }
}

fn backoff(attempt: Int) -> Int {
  int.min(
    backoff_limit_ms,
    1000 * int.bitwise_shift_left(1, int.min(attempt, 5)),
  )
}

/// The relay to the move's target, checked to speak this daemon's protocol.
/// The move's `reason` names each wait on the way.
fn reach(driver: Driver, move: Move) -> Result(Relay, Trouble) {
  use #(ssh_target, parsed) <- result.try(
    remote(move.target) |> result.map_error(Refused),
  )
  let host = host_name(parsed)
  let waiting = fn(reason) {
    let _ = note(driver, Some(reason))
    Nil
  }
  use relay <- result.try(connect(
    ssh_target,
    host,
    ssh.boot_wait_ms,
    relay_open_ms,
    waiting,
  ))
  let checked = {
    waiting("asking the albedo daemon on " <> host <> " for its protocol")
    use theirs <- result.try(target_protocol(relay, call_ms))
    compatible(host, theirs) |> result.map_error(Refused)
  }
  case checked {
    Ok(_) -> {
      let _ = note(driver, None)
      Ok(relay)
    }
    Error(trouble) -> {
      close(relay.port)
      Error(trouble)
    }
  }
}

fn advance(driver: Driver, move: Move, relay: Relay) -> Result(Step, Trouble) {
  let ledger = driver.ledger
  case move.state {
    "checking" ->
      case store.snapshot(ledger, transfers.scope(_, move.session)) {
        // From here on what these sessions run is reported to the target at
        // finish (`ran_schedule`, `occurrences`).
        Ok(#(_, _, sessions)) ->
          store.write(
            ledger,
            "UPDATE moves SET state='exporting',reason=NULL,sessions=?,since=?,updated_at=? WHERE id=?",
            [
              sqlight.text(json.to_string(json.array(sessions, json.string))),
              sqlight.int(clock.system_ms()),
              sqlight.int(clock.system_ms()),
              sqlight.text(driver.id),
            ],
          )
          |> retried
          |> result.replace(Next)
        Error(Refusal("session_busy", detail)) -> Ok(Waiting(detail))
        Error(refusal) -> Error(Refused(refusal))
      }
    "exporting" ->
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
          use _ <- result.try(set_state(driver, "checking"))
          Ok(Waiting(detail))
        }
        Error(refusal) -> Error(Refused(refusal))
        Ok(_) -> {
          use status <- result.try(stage(driver, move, relay))
          use _ <- result.try(
            store.write(
              ledger,
              "UPDATE moves SET state='copying',reason=NULL,bytes_total=?,bytes_done=?,updated_at=? WHERE id=?",
              [
                sqlight.int(status.bytes),
                sqlight.int(int.sum(status.received)),
                sqlight.int(clock.system_ms()),
                sqlight.text(driver.id),
              ],
            )
            |> retried,
          )
          Ok(Next)
        }
      }
    "copying" -> {
      use status <- result.try(stage(driver, move, relay))
      use _ <- result.try(copy(driver, relay, status))
      case
        call_json(
          relay,
          "POST",
          imports(driver.id) <> "/ready",
          "",
          import_status(),
        )
      {
        Ok(_) -> set_state(driver, "activating")
        // A segment that failed its check was dropped there: send it again.
        Error(Refused(Refusal(code, detail)))
          if code == "segment_invalid" || code == "segment_incomplete"
        -> Error(Flaky(detail))
        Error(trouble) -> Error(trouble)
      }
    }
    _ -> activate(driver, relay)
  }
}

/// The target's status for this transfer, staging the manifest there first
/// (a repeat answers what already arrived).
fn stage(driver: Driver, move: Move, relay: Relay) -> Result(Status, Trouble) {
  use manifest <- result.try(
    transfers.exported(driver.ledger, driver.id) |> result.map_error(Refused),
  )
  use #(_, parsed) <- result.try(
    remote(move.target) |> result.map_error(Refused),
  )
  let path = case parsed {
    location.Remote(_, _, path) -> path
    location.Local(path) -> path
  }
  call_json(
    relay,
    "PUT",
    imports(driver.id) <> "?workspace=" <> uri.percent_encode(path),
    manifest,
    import_status(),
  )
}

/// Sends every segment from where the target's copy ends.
fn copy(driver: Driver, relay: Relay, status: Status) -> Result(Nil, Trouble) {
  use manifest <- result.try(
    transfers.exported(driver.ledger, driver.id)
    |> result.try(transfers.decode_manifest)
    |> result.map_error(Refused),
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
  relay: Relay,
  index: Int,
  offset: Int,
  bytes: Int,
  done: Int,
) -> Result(Int, Trouble) {
  use <- bool.guard(offset >= bytes, Ok(done))
  use chunk <- result.try(
    transfers.export_chunk(driver.ledger, driver.home, driver.id, index, offset)
    |> result.map_error(Refused),
  )
  let size = bit_array.byte_size(chunk)
  use <- bool.guard(
    size == 0,
    Error(Flaky("segment " <> int.to_string(index) <> " ended early here")),
  )
  use answer <- result.try(call(
    relay,
    "PUT",
    imports(driver.id)
      <> "/segments/"
      <> int.to_string(index)
      <> "?offset="
      <> int.to_string(offset),
    "application/octet-stream",
    chunk,
    call_ms,
  ))
  use _ <- result.try(answered(answer, import_status()))
  let done = done + size
  use _ <- result.try(
    store.write(
      driver.ledger,
      "UPDATE moves SET bytes_done=?,reason=NULL,updated_at=? WHERE id=?",
      [
        sqlight.int(done),
        sqlight.int(clock.system_ms()),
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
fn activate(driver: Driver, relay: Relay) -> Result(Step, Trouble) {
  use _ <- result.try(call_json(
    relay,
    "POST",
    imports(driver.id) <> "/activate",
    "",
    import_status(),
  ))
  use status <- result.try(settled(driver, relay))
  use sessions <- result.try(sessions(driver.ledger, driver.id) |> retried)
  use bindings <- result.try(
    armed(driver.ledger, driver.adapters, sessions) |> retried,
  )
  let bindings = list.map(bindings, located(relay, _))
  store.write(
    driver.ledger,
    "UPDATE moves SET state='checklist',reason=NULL,bytes_done=bytes_total,target_session=?,target_home=?,lost=?,bindings=?,updated_at=? WHERE id=?",
    [
      sqlight.nullable(sqlight.text, status.session),
      sqlight.nullable(sqlight.text, status.home),
      sqlight.text(json.to_string(json.array(status.lost, json.string))),
      sqlight.text(stored_bindings(bindings)),
      sqlight.int(clock.system_ms()),
      sqlight.text(driver.id),
    ],
  )
  |> retried
  |> result.replace(Next)
}

/// A binding with its url on the target, read from the owner's route there;
/// none when the target has no such route or no url for it.
fn located(relay: Relay, binding: Binding) -> Binding {
  case binding.found.locate {
    Some(path) -> {
      let new_url =
        call_json(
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
fn settled(driver: Driver, relay: Relay) -> Result(Status, Trouble) {
  use status <- result.try(call_json(
    relay,
    "GET",
    imports(driver.id),
    "",
    import_status(),
  ))
  case status.state, status.error {
    "active", _ -> Ok(status)
    _, Some(error) ->
      Error(Flaky("the target's import stopped: " <> error.detail))
    "importing", None | "installing", None | "ready", None -> {
      clock.sleep(poll_ms)
      settled(driver, relay)
    }
    state, None ->
      Error(
        Refused(Refusal("transfer_state", "the target's import is " <> state)),
      )
  }
}

/// A target's import as `GET /transfers/{id}/import` answers it.
type Status {
  Status(
    state: String,
    bytes: Int,
    received: List(Int),
    session: Option(String),
    home: Option(String),
    lost: List(String),
    error: Option(Refusal),
  )
}

fn import_status() -> decode.Decoder(Status) {
  use state <- decode.field("state", decode.string)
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

fn set_state(driver: Driver, state: String) -> Result(Step, Trouble) {
  store.write(
    driver.ledger,
    "UPDATE moves SET state=?,reason=NULL,updated_at=? WHERE id=?",
    [
      sqlight.text(state),
      sqlight.int(clock.system_ms()),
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
      sqlight.int(clock.system_ms()),
      sqlight.text(driver.id),
    ],
  )
}

fn fail(driver: Driver, refusal: Refusal) -> Result(Nil, String) {
  store.write(
    driver.ledger,
    "UPDATE moves SET state='failed',reason=NULL,error_code=?,error_detail=?,updated_at=? WHERE id=?",
    [
      sqlight.text(refusal.code),
      sqlight.text(refusal.detail),
      sqlight.int(clock.system_ms()),
      sqlight.text(driver.id),
    ],
  )
}

/// A ledger write that failed here is tried again, like a dropped target.
fn retried(outcome: Result(a, String)) -> Result(a, Trouble) {
  result.map_error(outcome, fn(reason) { Flaky("storage: " <> reason) })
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
    adapter.bindings(ledger, sessions)
    |> absent
    |> result.map(list.map(_, Binding(adapter.name, _, "pending", None)))
  })
  |> result.map(list.flatten)
}

/// An extension that was never enabled here has no table: nothing of it.
fn absent(found: Result(List(a), String)) -> Result(List(a), String) {
  case found {
    Error(reason) ->
      case string.contains(reason, "no such table") {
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
  use move <- result.try(read(ledger, id))
  case move.state {
    "active" -> Ok(move)
    "checklist" -> {
      let outcome = case finished(ledger, adapters, move) {
        Ok(_) -> Ok(Nil)
        Error(refusal) ->
          store.write(
            ledger,
            "UPDATE moves SET error_code=?,error_detail=?,updated_at=? WHERE id=? AND state='checklist'",
            [
              sqlight.text(refusal.code),
              sqlight.text(refusal.detail),
              sqlight.int(clock.system_ms()),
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
        "the move is " <> state <> "; it finishes from its checklist",
      ))
  }
}

fn finished(
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  move: Move,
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
      sqlight.int(clock.system_ms()),
      sqlight.text(move.id),
    ])
    |> storage,
  )
  let failed = list.filter(bindings, fn(binding) { binding.status == "failed" })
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
  use _ <- result.try(report(ledger, adapters, move, sessions))
  use moved <- result.map(mark_moved(ledger, move, sessions) |> storage)
  // The live actors of these sessions refuse new input from now on.
  list.each(sessions, fn(session) {
    registry_call(watchers(), session, 1, [moved], Nil, Nil)
  })
}

/// Disarms one binding through its owner; one already disarmed stays so.
fn disarm(
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  binding: Binding,
) -> Binding {
  let outcome = case binding.status {
    "disarmed" -> Ok(Nil)
    _ ->
      case list.find(adapters, fn(adapter) { adapter.name == binding.owner }) {
        Ok(adapter) -> adapter.disarm(ledger, binding.found)
        Error(_) -> Error("no extension " <> binding.owner <> " here")
      }
  }
  case outcome {
    Ok(_) -> Binding(..binding, status: "disarmed", error: None)
    Error(reason) -> Binding(..binding, status: "failed", error: Some(reason))
  }
}

/// Tells the target what the sessions ran here after their export, so it
/// skips those; nothing to tell needs no connection.
fn report(
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  move: Move,
  sessions: List(String),
) -> Result(Nil, Refusal) {
  use found <- result.try(
    occurrences(ledger, adapters, move.id, sessions) |> storage,
  )
  use <- bool.guard(found == [], Ok(Nil))
  let unreachable = fn(why) {
    Refusal("target_unreachable", why <> "; finish again once it is back")
  }
  use #(ssh_target, parsed) <- result.try(remote(move.target))
  let host = host_name(parsed)
  use relay <- result.try(
    connect(ssh_target, host, finish_ssh_ms, finish_relay_ms, unobserved)
    |> result.map_error(fn(trouble) {
      case trouble {
        Transport(why) | Flaky(why) -> unreachable(why)
        Refused(refusal) -> refusal
      }
    }),
  )
  let body =
    json.object([
      #(
        "occurrences",
        json.array(list.take(found, 10_000), fn(occurrence) {
          json.object([
            #("kind", json.string(occurrence.kind)),
            #("origin", json.string(occurrence.origin)),
            #("key", json.string(occurrence.key)),
            #("detail", json.nullable(occurrence.detail, json.string)),
          ])
        }),
      ),
    ])
    |> json.to_string
  let sent =
    call_json(
      relay,
      "POST",
      imports(move.id) <> "/occurrences",
      body,
      decode.field("recorded", decode.int, decode.success),
    )
  close(relay.port)
  case sent {
    Ok(_) -> Ok(Nil)
    Error(Refused(refusal)) -> Error(refusal)
    Error(Transport(why)) | Error(Flaky(why)) -> Error(unreachable(why))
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
      "SELECT origin,key FROM move_occurrences WHERE move=? AND kind='schedule'",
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
      adapter.occurrences(ledger, sessions, since) |> absent
    }),
  )
  use letters <- result.try(store.read(
    ledger,
    "SELECT id FROM mail WHERE kind IN ('event_tool','event_turn') AND created_at>=? AND recipient IN (SELECT value FROM json_each(?))",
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
  let now = clock.system_ms()
  let moved = Moved(target_host(move.target), move.target, move.id, now)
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
      "UPDATE moves SET state='active',reason=NULL,error_code=NULL,error_detail=NULL,updated_at=? WHERE id=?",
      [sqlight.int(now), sqlight.text(move.id)],
    )
  })
  |> result.replace(moved)
}

/// Called by a session actor as it starts, before it reads `moved`: `tell`
/// hands it the record once a move of it finishes while it is live.
pub fn watch(session: String, tell: fn(Moved) -> Nil) -> Nil {
  registry_register(watchers(), session, tell)
}

pub fn unwatch(session: String) -> Nil {
  registry_forget(watchers(), session)
}

fn watchers() -> atom.Atom {
  atom.create("albedo_session_moves")
}

@external(erlang, "albedo_registry", "register")
fn registry_register(
  table: atom.Atom,
  session: String,
  tell: fn(Moved) -> Nil,
) -> Nil

@external(erlang, "albedo_registry", "forget")
fn registry_forget(table: atom.Atom, session: String) -> Nil

@external(erlang, "albedo_registry", "call")
fn registry_call(
  table: atom.Atom,
  session: String,
  arity: Int,
  arguments: List(Moved),
  missing: Nil,
  crashed: Nil,
) -> Nil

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
      "INSERT OR IGNORE INTO move_occurrences(move,kind,origin,key) SELECT m.id,'schedule',?,? FROM moves m,json_each(m.sessions) s WHERE s.value=? AND m.state IN ('exporting','copying','activating','checklist')",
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
      case adapter.refuse(ledger, arrival) {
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
/// again. A letter from another agent goes back to its sender saying where
/// the session is now; any other goes to `refuse`.
pub fn refuse_letter(
  ledger: store.Store,
  adapters: List(transfer.Adapter),
  letter: mail.Letter,
  reason: String,
) -> Nil {
  let _ =
    store.write(
      ledger,
      "UPDATE mail SET delivered_at=?,last_error=? WHERE id=? AND delivered_at IS NULL",
      [
        sqlight.int(clock.system_ms()),
        sqlight.text(reason),
        sqlight.text(letter.id),
      ],
    )
  case letter.kind {
    mail.Task | mail.RequestLetter | mail.Message | mail.Answer(_) ->
      bounce(ledger, letter)
    kind ->
      refuse(
        ledger,
        adapters,
        transfer.Arrival(mail.kind_name(kind), letter.id, letter.recipient),
      )
  }
}

/// Writes back to the sender of a refused letter, from the moved session,
/// where to send it instead. Written after the refusal settled, it is the
/// reply an open request waits for. A sender that moved too is not written
/// to, so two moved sessions do not bounce letters between them.
fn bounce(ledger: store.Store, letter: mail.Letter) -> Nil {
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
  letter: mail.Letter,
  sender: String,
  record: Moved,
) -> Nil {
  let name = family.name_of(ledger, letter.recipient)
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
    mail.post(ledger, mail.new_id(), sender, from, name, mail.Message, body)
  {
    Ok(reply) -> {
      let _ = mail.deliver(reply)
      Nil
    }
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
        note.wrap(
          "moved",
          what
            <> " arrived after this session moved to "
            <> record.host
            <> " ("
            <> record.workspace
            <> "). It did not run here, and this daemon refuses it from now on; the session goes on there.",
        )
      case session_notes.record(ledger, session, text) {
        Ok(_) -> Nil
        Error(reason) ->
          io.println_error(
            "moves: note for " <> session <> " not recorded: " <> reason,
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

@external(erlang, "albedo_moves", "claim")
fn claim(id: String) -> Bool

@external(erlang, "albedo_moves", "open")
fn open(
  argv: List(String),
  command: String,
  auth_sock: Option(String),
  timeout_ms: Int,
) -> Result(#(Port, BitArray), String)

@external(erlang, "albedo_moves", "call")
fn relay_call(
  port: Port,
  header: BitArray,
  body: BitArray,
  timeout_ms: Int,
) -> Result(#(BitArray, BitArray), String)

@external(erlang, "albedo_moves", "close")
fn close(port: Port) -> Nil
