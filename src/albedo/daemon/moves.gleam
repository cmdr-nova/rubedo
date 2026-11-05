//// Moving a session to another daemon, driven by the source daemon: one
//// `POST /sessions/{id}/move` records the move here and a driver process
//// carries it through `checking`, `exporting`, `copying` and `activating` to
//// `active`, then marks the session moved. A client that goes away does not
//// stop it, and a daemon restart resumes it from its state (`resume`).
////
//// The driver reaches the target over one ssh connection running
//// `albedo_transfer_relay.py` from the staged bundle, which forwards framed
//// HTTP calls to the target's loopback daemon with that daemon's own token;
//// the token never leaves the target. robot-docs/workspaces.md has the rest.

import albedo/clock
import albedo/daemon/http_api
import albedo/daemon/store
import albedo/daemon/transfers.{type Refusal, Refusal}
import albedo/harness/location
import albedo/harness/ssh
import albedo/transfer
import gleam/bit_array
import gleam/bool
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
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
  "CREATE TABLE IF NOT EXISTS moves(id TEXT PRIMARY KEY,session TEXT NOT NULL,target TEXT NOT NULL,state TEXT NOT NULL CHECK(state IN ('checking','exporting','copying','activating','active','failed')),reason TEXT,error_code TEXT,error_detail TEXT,bytes_done INTEGER NOT NULL DEFAULT 0,bytes_total INTEGER NOT NULL DEFAULT 0,target_session TEXT,target_home TEXT,lost TEXT NOT NULL DEFAULT '[]',created_at INTEGER NOT NULL,updated_at INTEGER NOT NULL);"

/// The moves ledger, and the `moved` column of `sessions`.
pub fn initialise(ledger: store.Store) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    use _ <- result.try(store.exec(db, schema))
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

/// The `moved` field of a session's representation.
pub fn moved_field(
  ledger: store.Store,
  session: String,
) -> List(#(String, json.Json)) {
  let record = moved(ledger, session) |> result.unwrap(None)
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
      "SELECT id,session,target,state,reason,error_code,error_detail,bytes_done,bytes_total,target_session,target_home,lost FROM moves WHERE id=?",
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
  ))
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
    "SELECT id FROM moves WHERE state NOT IN ('active','failed')",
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
      case connect(ssh_target, host, preflight_ssh_ms, preflight_relay_ms) {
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

fn connect(
  ssh_target: String,
  host: String,
  ssh_ms: Int,
  relay_ms: Int,
) -> Result(Relay, Trouble) {
  use found <- result.try(
    ssh.ready(ssh_target, ssh_ms)
    |> result.map_error(fn(failure) { Transport(ssh.describe(host, failure)) }),
  )
  let commands = found.commands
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
          None -> reach(move)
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
fn reach(move: Move) -> Result(Relay, Trouble) {
  use #(ssh_target, parsed) <- result.try(
    remote(move.target) |> result.map_error(Refused),
  )
  let host = host_name(parsed)
  use relay <- result.try(connect(
    ssh_target,
    host,
    ssh.boot_wait_ms,
    relay_open_ms,
  ))
  let checked = {
    use theirs <- result.try(target_protocol(relay, call_ms))
    compatible(host, theirs) |> result.map_error(Refused)
  }
  case checked {
    Ok(_) -> Ok(relay)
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
        Ok(_) -> set_state(driver, "exporting")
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
    _ -> activate(driver, move, relay)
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
/// for it to go live, then marks the moved sessions here.
fn activate(driver: Driver, move: Move, relay: Relay) -> Result(Step, Trouble) {
  use _ <- result.try(call_json(
    relay,
    "POST",
    imports(driver.id) <> "/activate",
    "",
    import_status(),
  ))
  use status <- result.try(settled(driver, relay))
  use manifest <- result.try(
    transfers.exported(driver.ledger, driver.id)
    |> result.try(transfers.decode_manifest)
    |> result.map_error(Refused),
  )
  use #(_, parsed) <- result.try(
    remote(move.target) |> result.map_error(Refused),
  )
  let now = clock.system_ms()
  let record =
    json.object([
      #("host", json.string(host_name(parsed))),
      #("workspace", json.string(move.target)),
      #("transfer_id", json.string(driver.id)),
      #("at", json.int(now)),
    ])
    |> json.to_string
  let marked =
    store.query(driver.ledger, fn(db) {
      use <- store.transaction(db)
      use _ <- result.try(
        list.try_each(manifest.sessions, fn(session) {
          store.run(db, "UPDATE sessions SET moved=? WHERE id=?", [
            sqlight.text(record),
            sqlight.text(session),
          ])
        }),
      )
      store.run(
        db,
        "UPDATE moves SET state='active',reason=NULL,bytes_done=bytes_total,target_session=?,target_home=?,lost=?,updated_at=? WHERE id=?",
        [
          sqlight.nullable(sqlight.text, status.session),
          sqlight.nullable(sqlight.text, status.home),
          sqlight.text(json.to_string(json.array(status.lost, json.string))),
          sqlight.int(now),
          sqlight.text(driver.id),
        ],
      )
    })
  marked |> retried |> result.replace(Next)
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
