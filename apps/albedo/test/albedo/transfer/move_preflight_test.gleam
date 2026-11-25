//// Before a move, preflight asks the target whether it would take the
//// session (robot-docs/workspaces.md, "Moving a session"): its daemon
//// reachable, its transfer protocol this daemon's, its schema taking every
//// column the export sends, and the session able to run there. It writes
//// nothing on either side. A defect offers a move the target will refuse at
//// staging, refuses one it would take, or leaves a receipt behind. The
//// target is an in-process daemon whose `/transfers/check` runs on its real
//// store; the profile answer is scripted, since it reads the target's own
//// provider configuration.

import albedo/support/store_fixture
import albedo/transfer/moves
import albedo/transfer/relays
import albedo/transfer/transfer_pair.{type Daemon}
import albedo/transfer/transfers
import albedo_sdk/store
import albedo_sdk/transfer
import albedo_sqlite
import gleam/bit_array
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None, Some}
import gleam/string

pub fn a_compatible_target_is_offered_and_nothing_is_written_test() -> Nil {
  use source, target, session <- pair
  // An import the target staged long ago, which its staging would expire:
  // preflight must leave it.
  let assert Ok(_) =
    store_fixture.write(
      target.ledger,
      "INSERT INTO transfers(id,role,intent,state,manifest,bytes,created_at,updated_at,workspace) VALUES('0195f3a2-0000-7000-8000-00000000beef','import','old','staging','{}',21,0,0,'/old')",
      [],
    )
  let assert Ok(found) =
    moves.preflight_with(
      source.ledger,
      source.home,
      transfer_pair.adapters(source),
      session,
      "vassago:/w",
      reaching(target, transfer.protocol),
    )
  assert found.available
  assert found.code == None
  assert found.protocol == Some(transfer.protocol)
  assert found.home == Some(target.home)
  assert written(source) == 0
  assert written(target) == 1
}

/// A newer source sends a column the target's table lacks: the target is
/// older, which preflight says before any byte moves.
pub fn a_column_the_target_lacks_refuses_the_move_test() -> Nil {
  use source, target, session <- pair
  let assert Ok(_) =
    store.query(source.ledger, albedo_sqlite.exec(
      "ALTER TABLE sessions ADD COLUMN check_probe TEXT",
      on: _,
    ))
  let assert Ok(found) =
    moves.preflight_with(
      source.ledger,
      source.home,
      transfer_pair.adapters(source),
      session,
      "vassago:/w",
      reaching(target, transfer.protocol),
    )
  assert !found.available
  assert found.code == Some("transfer_target_older")
  let assert Some(reason) = found.reason
  assert string.contains(reason, "core/sessions here lacks check_probe")
  assert written(source) == 0
  assert written(target) == 0
}

pub fn another_protocol_is_refused_naming_the_side_to_update_test() -> Nil {
  use source, target, session <- pair
  let ask = fn(theirs) {
    let assert Ok(found) =
      moves.preflight_with(
        source.ledger,
        source.home,
        transfer_pair.adapters(source),
        session,
        "vassago:/w",
        reaching(target, theirs),
      )
    found
  }
  let older = ask(transfer.protocol - 1)
  assert !older.available
  assert older.code == Some("transfer_protocol")
  let assert Some(reason) = older.reason
  assert string.contains(reason, "update albedo on vassago")
  let newer = ask(transfer.protocol + 1)
  let assert Some(reason) = newer.reason
  assert string.contains(reason, "update albedo on this machine")
}

/// A target out of reach is unavailable with ssh's own words, and no
/// protocol, rather than an error.
pub fn an_unreachable_target_is_unavailable_with_its_reason_test() -> Nil {
  use source, _target, session <- pair
  let assert Ok(found) =
    moves.preflight_with(
      source.ledger,
      source.home,
      transfer_pair.adapters(source),
      session,
      "gone:/srv/project",
      fn(_, _, _, _, _) {
        Error(relays.Transport(
          "can't reach gone: ssh: connect to host gone port 22: Connection refused",
        ))
      },
    )
  assert !found.available
  assert found.host == "gone"
  assert found.protocol == None
  let assert Some(reason) = found.reason
  assert string.contains(reason, "Connection refused")
}

fn pair(run: fn(Daemon, Daemon, String) -> Nil) -> Nil {
  let source = transfer_pair.start()
  let target = transfer_pair.start()
  transfer_pair.session(source, "s", "/source", ["hello"])
  run(source, target, "s")
  transfer_pair.stop(source)
  transfer_pair.stop(target)
}

/// Transfer receipts and moves a daemon holds.
fn written(daemon: Daemon) -> Int {
  let assert Ok([n]) =
    store_fixture.read(
      daemon.ledger,
      "SELECT (SELECT count(*) FROM transfers)+(SELECT count(*) FROM moves)",
      [],
      decode.field(0, decode.int, decode.success),
    )
  n
}

/// A relay to `target`, speaking transfer protocol `protocol`.
fn reaching(target: Daemon, protocol: Int) -> relays.Connector {
  fn(_, _, _, _, _) {
    Ok(
      relays.Relay(
        home: target.home,
        send: fn(method, path, _content_type, body, _timeout) {
          Ok(route(target, protocol, method, path, body))
        },
        close: fn() { Nil },
      ),
    )
  }
}

fn route(
  target: Daemon,
  protocol: Int,
  method: String,
  path: String,
  body: BitArray,
) -> #(Int, BitArray) {
  let assert Ok(text) = bit_array.to_string(body)
  case method, path {
    "GET", "/transfers/protocol" ->
      reply(200, json.object([#("protocol", json.int(protocol))]))
    "POST", "/transfers/check" ->
      case
        transfers.check(target.ledger, transfer_pair.adapters(target), [], text)
      {
        Ok(Nil) -> reply(200, json.object([]))
        Error(refusal) ->
          reply(
            422,
            json.object([
              #("code", json.string(refusal.code)),
              #("detail", json.string(refusal.detail)),
            ]),
          )
      }
    "POST", "/transfers/runs-there" -> {
      let assert Ok(sessions) =
        json.parse(
          text,
          decode.field(
            "sessions",
            decode.list(decode.field(
              "session_id",
              decode.string,
              decode.success,
            )),
            decode.success,
          ),
        )
      reply(
        200,
        json.object([
          #(
            "sessions",
            json.array(sessions, fn(session) {
              json.object([
                #("session_id", json.string(session)),
                #("ok", json.bool(True)),
                #("problem", json.null()),
                #("alternatives", json.array([], json.string)),
              ])
            }),
          ),
        ]),
      )
    }
    _, _ -> reply(404, json.object([]))
  }
}

fn reply(status: Int, body: json.Json) -> #(Int, BitArray) {
  #(status, bit_array.from_string(json.to_string(body)))
}
