//// Letters between sessions on two daemons after a move. The source can
//// always reach the target over its own ssh (`transfer/relays.gleam`); the
//// target usually can't reach the source (a laptop asleep), so the source
//// drives both directions:
////
//// - a letter for a moved session is stored here, settled in `mail`, and
////   queued in `mail_outbox` (`push`); one pusher per target sends what waits
////   to `POST /mail/forwarded` and goes quiet when nothing does.
//// - a letter from a moved session to a relative left on the source is
////   queued in the target's `mail_outbox` (`pull`); the source keeps one
////   long-poll open (`POST /mail/forwarded/collect`, `collect_from`) while it
////   has sessions related to moved ones, acknowledging what it admitted on
////   the next call.
////
//// Either side admits a letter once by its id. A peer is a `host:/abs`
//// move target where this daemon pushes, or the identity of the daemon that
//// collects from here. A letter that waits a day bounces to its sender.

import albedo/session/family as daemon_family
import albedo/storage/mail
import albedo/transfer/relays
import albedo/transfer/transfers
import albedo/workspace/ssh
import albedo_clock
import albedo_process/registry.{type Registry}
import albedo_sdk/family
import albedo_sdk/letter as mail_value
import albedo_sdk/session_identity as identity
import albedo_sdk/session_info
import albedo_sdk/settings
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

/// How long a letter waits for its daemon before it bounces: a day of wall
/// clock, compared with the wall-clock time it was queued. It is not a timer,
/// so a test time scale does not shorten it; a test passes `bounce_expired`
/// the time it needs instead.
const bounce_after_ms = 86_400_000

/// How long one collect call waits for a letter before it answers empty.
pub const collect_wait_ms = 300_000

const batch = 50

const relay_open_ms = 30_000

/// A letter as it crosses between daemons.
pub type Wire {
  Wire(
    id: String,
    recipient: String,
    sender: String,
    sender_name: String,
    kind: String,
    body: String,
  )
}

/// What the admitting daemon says of one letter: taken (`error` None), to
/// send again later (`retry`, a full inbox), or refused for good.
pub type Ack {
  Ack(id: String, error: Option(String), retry: Bool)
}

// ---- sending ----------------------------------------------------------------

/// One agent writes to another, wherever it lives: here (`mail.send_to`),
/// moved to another daemon (pushed there), or on the daemon this one's
/// session moved from (collected from here).
pub fn send(
  db: store.Store,
  from: String,
  to: String,
  body: String,
  kind: mail_value.Kind,
) -> Result(mail_value.Receipt, String) {
  use destination <- result.try(family.locate(
    storage.host(db),
    from,
    to,
    daemon_family.correspondents(db),
  ))
  case destination {
    identity.Here(address) ->
      case moved_to(db, address.session) {
        None -> mail.send_to(db, from, address, body, kind)
        Some(#(peer, host)) -> {
          use letter <- result.try(mail.post(
            db,
            mail.new_id(),
            address.session,
            Some(from),
            family.name_of(storage.host(db), from),
            kind,
            body,
          ))
          use _ <- result.try(settle(db, letter.id))
          use _ <- result.try(queue(db, wire(letter, from), peer, host))
          wake(db, peer)
          receipt(db, letter.id, address)
        }
      }
    identity.There(address, peer, host) -> {
      use _ <- result.try(mail.check(body, Some(from), address.session))
      let letter =
        Wire(
          mail.new_id(),
          address.session,
          from,
          family.name_of(storage.host(db), from),
          mail.kind_name(kind),
          body,
        )
      use _ <- result.try(queue(db, letter, peer, host))
      wake(db, peer)
      receipt(db, letter.id, address)
    }
  }
}

fn receipt(
  db: store.Store,
  id: String,
  address: identity.Address,
) -> Result(mail_value.Receipt, String) {
  use forwarding <- result.map(mail.forwarding_text(db, id))
  mail_value.Receipt(id, address.session, address.name, "queued", forwarding)
}

/// A letter the dispatcher found for a moved session: one from a session
/// here is pushed to where it moved; False for anything else, which the
/// caller refuses as before.
pub fn forward(db: store.Store, letter: mail_value.Letter) -> Bool {
  let agent = case letter.kind {
    mail_value.Task
    | mail_value.RequestLetter
    | mail_value.Message
    | mail_value.Answer(_)
    | mail_value.Stopped(..) -> True
    _ -> False
  }
  case agent, letter.sender {
    True, Some(sender) ->
      case moved_to(db, sender), moved_to(db, letter.recipient) {
        None, Some(#(peer, host)) ->
          case queue(db, wire(letter, sender), peer, host) {
            Ok(_) -> {
              wake(db, peer)
              True
            }
            Error(reason) -> {
              io.println_error("forwarding: letter not queued: " <> reason)
              False
            }
          }
        _, _ -> False
      }
    _, _ -> False
  }
}

fn wire(letter: mail_value.Letter, sender: String) -> Wire {
  Wire(
    letter.id,
    letter.recipient,
    sender,
    letter.sender_name,
    mail.kind_name(letter.kind),
    letter.body,
  )
}

/// Where a moved session went: the move's `host:/abs` target and its host.
fn moved_to(db: store.Store, session: String) -> Option(#(String, String)) {
  let record = {
    use host <- decode.field("host", decode.string)
    use workspace <- decode.field("workspace", decode.string)
    decode.success(#(workspace, host))
  }
  store.read(
    db,
    "SELECT moved FROM sessions WHERE id=? AND moved IS NOT NULL",
    [sqlight.text(session)],
    decode.field(0, decode.string, decode.success),
  )
  |> result.unwrap([])
  |> list.first
  |> result.try(fn(text) {
    json.parse(text, record) |> result.replace_error(Nil)
  })
  |> option.from_result
}

/// Marks a stored letter settled here so the dispatcher leaves it; it counts
/// as delivered from now, so a request waits for an answer from now on.
fn settle(db: store.Store, id: String) -> Result(Nil, String) {
  store.write(
    db,
    "UPDATE mail SET delivered_at=? WHERE id=? AND delivered_at IS NULL",
    [sqlight.int(albedo_clock.system_ms()), sqlight.text(id)],
  )
}

fn queue(
  db: store.Store,
  letter: Wire,
  peer: String,
  host: String,
) -> Result(Nil, String) {
  store.write(
    db,
    "INSERT OR IGNORE INTO mail_outbox(id,recipient,sender,sender_name,kind,body,created_at,peer,host,direction) VALUES(?,?,?,?,?,?,?,?,?,?)",
    [
      sqlight.text(letter.id),
      sqlight.text(letter.recipient),
      sqlight.text(letter.sender),
      sqlight.text(letter.sender_name),
      sqlight.text(letter.kind),
      sqlight.text(letter.body),
      sqlight.int(albedo_clock.system_ms()),
      sqlight.text(peer),
      sqlight.text(host),
      sqlight.text(direction(peer)),
    ],
  )
}

/// Pushed to a `host:/abs` target, collected by a daemon's identity.
fn direction(peer: String) -> String {
  case string.contains(peer, ":") {
    True -> "push"
    False -> "pull"
  }
}

/// Starts or wakes what carries `peer`'s letters: its pusher, or the
/// collect call waiting here.
fn wake(db: store.Store, peer: String) -> Nil {
  case direction(peer) {
    "push" -> push(db, peer)
    _ -> registry.call(listeners(), peer, missing: Nil, crashed: Nil)
  }
}

// ---- pushing ----------------------------------------------------------------

/// Wakes `peer`'s pusher, starting one when none runs.
pub fn push(db: store.Store, peer: String) -> Nil {
  let name = "push " <> peer
  case poke(name) {
    True -> Nil
    False -> start(name, fn() { pusher(db, peer, None, 0) })
  }
}

fn pusher(
  db: store.Store,
  peer: String,
  relay: Option(relays.Relay),
  attempt: Int,
) -> Nil {
  case waiting(db, "push", peer) {
    Error(reason) -> {
      io.println_error("forwarding: outbox unreadable: " <> reason)
      close(relay)
    }
    Ok([]) -> close(relay)
    Ok(letters) -> {
      let sent = {
        use relay <- result.try(case relay {
          Some(relay) -> Ok(relay)
          None -> relays.reach(peer, ssh.boot_wait_ms, relay_open_ms)
        })
        relays.call_json(
          relay,
          "POST",
          "/mail/forwarded",
          json.to_string(
            json.object([
              #("origin", json.string(identity())),
              #("host", json.string(hostname())),
              #("letters", json.array(letters, wire_json)),
            ]),
          ),
          decode.field("acks", decode.list(ack_decoder()), decode.success),
        )
        |> result.map(fn(acks) { #(relay, acks) })
        |> result.map_error(fn(trouble) {
          relays.close(relay.port)
          trouble
        })
      }
      case sent {
        Ok(#(relay, acks)) -> {
          let _ = reachable(db, peer)
          settle_acks(db, peer, letters, acks)
          pusher(db, peer, Some(relay), 0)
        }
        Error(trouble) -> {
          let _ = unreachable(db, peer, relays.describe(trouble))
          let _ = pause(relays.backoff(attempt))
          pusher(db, peer, None, attempt + 1)
        }
      }
    }
  }
}

fn close(relay: Option(relays.Relay)) -> Nil {
  case relay {
    Some(relay) -> relays.close(relay.port)
    None -> Nil
  }
}

/// Settles what the other daemon said of each letter sent from here.
fn settle_acks(
  db: store.Store,
  peer: String,
  letters: List(Wire),
  acks: List(Ack),
) -> Nil {
  list.each(acks, fn(ack) {
    case ack.error, ack.retry {
      None, _ ->
        log(
          store.write(
            db,
            "UPDATE mail_outbox SET delivered_at=?,last_error=NULL WHERE id=? AND peer=? AND delivered_at IS NULL",
            [
              sqlight.int(albedo_clock.system_ms()),
              sqlight.text(ack.id),
              sqlight.text(peer),
            ],
          ),
        )
      Some(_), True -> Nil
      Some(reason), False ->
        case list.find(letters, fn(letter) { letter.id == ack.id }) {
          Ok(letter) -> bounce(db, peer, letter, reason)
          Error(_) -> Nil
        }
    }
  })
}

/// The letters waiting for `peer` in one direction, oldest first.
fn waiting(
  db: store.Store,
  direction: String,
  peer: String,
) -> Result(List(Wire), String) {
  store.read(
    db,
    "SELECT id,recipient,sender,sender_name,kind,body FROM mail_outbox WHERE direction=? AND peer=? AND delivered_at IS NULL AND bounced_at IS NULL ORDER BY created_at,id LIMIT ?",
    [sqlight.text(direction), sqlight.text(peer), sqlight.int(batch)],
    {
      use id <- decode.field(0, decode.string)
      use recipient <- decode.field(1, decode.string)
      use sender <- decode.field(2, decode.string)
      use sender_name <- decode.field(3, decode.string)
      use kind <- decode.field(4, decode.string)
      use body <- decode.field(5, decode.string)
      decode.success(Wire(id, recipient, sender, sender_name, kind, body))
    },
  )
}

fn unreachable(
  db: store.Store,
  peer: String,
  why: String,
) -> Result(Nil, String) {
  store.write(
    db,
    "INSERT INTO mail_peers(peer,host,unreachable_since,last_error) VALUES(?,?,?,?) ON CONFLICT(peer) DO UPDATE SET unreachable_since=COALESCE(mail_peers.unreachable_since,excluded.unreachable_since),last_error=excluded.last_error",
    [
      sqlight.text(peer),
      sqlight.text(relays.target_host(peer)),
      sqlight.int(albedo_clock.system_ms()),
      sqlight.text(why),
    ],
  )
}

fn reachable(db: store.Store, peer: String) -> Result(Nil, String) {
  store.write(
    db,
    "UPDATE mail_peers SET unreachable_since=NULL,last_error=NULL WHERE peer=? AND unreachable_since IS NOT NULL",
    [sqlight.text(peer)],
  )
}

// ---- bouncing ---------------------------------------------------------------

/// Bounces every letter that waited a day, and starts a pusher for each
/// target with letters waiting (after a restart, or a pusher that stopped
/// as one was queued). The dispatcher calls it on its tick.
pub fn sweep(db: store.Store) -> Nil {
  bounce_expired(db, albedo_clock.system_ms())
  store.read(
    db,
    "SELECT DISTINCT peer FROM mail_outbox WHERE direction='push' AND delivered_at IS NULL AND bounced_at IS NULL",
    [],
    decode.field(0, decode.string, decode.success),
  )
  |> result.unwrap([])
  |> list.each(push(db, _))
}

/// Bounces, as of `now` in wall-clock milliseconds, every letter still
/// undelivered a day after it was queued. `sweep` passes the clock; a test
/// passes the time it needs.
pub fn bounce_expired(db: store.Store, now: Int) -> Nil {
  let cutoff = now - bounce_after_ms
  let expired =
    store.read(
      db,
      "SELECT id,recipient,sender,sender_name,kind,body,peer,host,direction FROM mail_outbox WHERE delivered_at IS NULL AND bounced_at IS NULL AND created_at<? ORDER BY created_at LIMIT ?",
      [sqlight.int(cutoff), sqlight.int(batch)],
      {
        use id <- decode.field(0, decode.string)
        use recipient <- decode.field(1, decode.string)
        use sender <- decode.field(2, decode.string)
        use sender_name <- decode.field(3, decode.string)
        use kind <- decode.field(4, decode.string)
        use body <- decode.field(5, decode.string)
        use peer <- decode.field(6, decode.string)
        use host <- decode.field(7, decode.string)
        use direction <- decode.field(8, decode.string)
        decode.success(#(
          Wire(id, recipient, sender, sender_name, kind, body),
          peer,
          host,
          direction,
        ))
      },
    )
    |> result.unwrap([])
  list.each(expired, fn(found) {
    let #(letter, peer, host, direction) = found
    let reason = case direction {
      "push" -> host <> " was out of reach for a day"
      _ -> host <> " did not collect it for a day"
    }
    bounce(db, peer, letter, reason)
  })
}

/// Writes back to a letter's sender that it was not delivered, from its
/// recipient, and marks it bounced. Written after the letter, it answers an
/// open request.
fn bounce(db: store.Store, peer: String, letter: Wire, reason: String) -> Nil {
  let marked =
    store.query(db, fn(connection) {
      store.rows(
        connection,
        "UPDATE mail_outbox SET bounced_at=?,last_error=? WHERE id=? AND bounced_at IS NULL AND delivered_at IS NULL RETURNING host",
        [
          sqlight.int(albedo_clock.system_ms()),
          sqlight.text(reason),
          sqlight.text(letter.id),
        ],
        decode.field(0, decode.string, decode.success),
      )
    })
  case marked {
    Ok([host]) -> {
      let name = recipient_name(db, letter)
      let body =
        "not delivered: "
        <> name
        <> " on "
        <> host
        <> " ("
        <> letter.recipient
        <> "): "
        <> reason
      let back =
        Wire(
          mail.new_id(),
          letter.sender,
          letter.recipient,
          name,
          mail.kind_name(mail_value.Message),
          body,
        )
      case admit_here(db, peer, host, back) {
        Ok(_) -> Nil
        Error(_) ->
          io.println_error(
            "forwarding: bounce not written back to " <> letter.sender,
          )
      }
    }
    Ok(_) -> Nil
    Error(reason) ->
      io.println_error("forwarding: bounce not marked: " <> reason)
  }
}

/// How the sender knows the recipient of a letter that bounced.
fn recipient_name(db: store.Store, letter: Wire) -> String {
  case
    family.remote(
      storage.host(db),
      letter.sender,
      letter.recipient,
      daemon_family.correspondents(db),
    )
  {
    Ok(Some(stub)) -> stub.name
    _ -> family.name_of(storage.host(db), letter.recipient)
  }
}

// ---- admitting --------------------------------------------------------------

/// Admits letters another daemon (`peer`, on `host`) sent here, each once by
/// its id: a repeat of one already here is taken again without a copy.
pub fn admit(
  db: store.Store,
  peer: String,
  host: String,
  letters: List(Wire),
) -> List(Ack) {
  list.map(letters, fn(letter) {
    case admit_here(db, peer, host, letter) {
      Ok(_) -> Ack(letter.id, None, False)
      Error(Full) -> Ack(letter.id, Some("recipient's inbox is full"), True)
      Error(Refused(reason)) -> Ack(letter.id, Some(reason), False)
    }
  })
}

type Admission {
  Full
  Refused(String)
}

fn admit_here(
  db: store.Store,
  peer: String,
  host: String,
  letter: Wire,
) -> Result(Nil, Admission) {
  use kind <- result.try(
    mail.parse_kind(letter.kind)
    |> result.replace_error(Refused("unknown letter kind " <> letter.kind)),
  )
  let found =
    store.read(
      db,
      "SELECT (SELECT count(*) FROM mail WHERE id=?1),(SELECT stage FROM sessions WHERE id=?2),(SELECT moved IS NOT NULL FROM sessions WHERE id=?2),(SELECT count(*) FROM sessions WHERE id=?3)",
      [
        sqlight.text(letter.id),
        sqlight.text(letter.recipient),
        sqlight.text(letter.sender),
      ],
      {
        use known <- decode.field(0, decode.int)
        use stage <- decode.field(1, decode.optional(decode.string))
        let stage =
          option.then(stage, fn(name) {
            session_info.parse_stage(name) |> option.from_result
          })
        use moved <- decode.field(2, decode.optional(decode.int))
        use local <- decode.field(3, decode.int)
        decode.success(#(known > 0, stage, moved == Some(1), local > 0))
      },
    )
  case found {
    Error(reason) -> Error(Refused(reason))
    Ok([#(True, _, _, _)]) -> Ok(Nil)
    Ok([#(False, Some(stage), False, local)])
      if stage != session_info.Importing
    -> {
      let sender = case local {
        True -> Some(letter.sender)
        False -> None
      }
      let stored =
        mail_value.Letter(
          letter.id,
          letter.recipient,
          sender,
          letter.sender_name,
          kind,
          letter.body,
          albedo_clock.system_ms(),
        )
      let inserted =
        store.query(db, fn(connection) {
          store.transaction(connection, fn() {
            use inserted <- result.try(mail.insert(connection, stored))
            case inserted, local {
              True, False ->
                store.run(
                  connection,
                  "INSERT OR IGNORE INTO mail_remote(letter,sender,peer,host) VALUES(?,?,?,?)",
                  [
                    sqlight.text(letter.id),
                    sqlight.text(letter.sender),
                    sqlight.text(peer),
                    sqlight.text(host),
                  ],
                )
                |> result.replace(True)
              _, _ -> Ok(inserted)
            }
          })
        })
      case inserted {
        Ok(True) -> Ok(Nil)
        Ok(False) -> Error(Full)
        Error(reason) -> Error(Refused(reason))
      }
    }
    Ok([#(False, Some(_), True, _)]) ->
      Error(Refused("the session moved on from this daemon"))
    Ok(_) -> Error(Refused("no such session here"))
  }
}

// ---- collecting -------------------------------------------------------------

/// Answers a collect call from `peer`: settles what it acknowledged, then
/// hands it the letters waiting for it, waiting up to `wait_ms` for one
/// when none does.
pub fn collect(
  db: store.Store,
  peer: String,
  host: String,
  acks: List(Ack),
  wait_ms: Int,
) -> Result(List(Wire), String) {
  use sent <- result.try(waiting(db, "pull", peer))
  settle_acks(db, peer, sent, acks)
  use _ <- result.try(
    store.write(
      db,
      "INSERT INTO mail_peers(peer,host,collected_at) VALUES(?,?,?) ON CONFLICT(peer) DO UPDATE SET host=excluded.host,collected_at=excluded.collected_at",
      [
        sqlight.text(peer),
        sqlight.text(host),
        sqlight.int(albedo_clock.system_ms()),
      ],
    ),
  )
  use found <- result.try(waiting(db, "pull", peer))
  case found {
    [] -> {
      let woken = process.new_subject()
      registry.register(listeners(), peer, fn() { process.send(woken, Nil) })
      let found = case waiting(db, "pull", peer) {
        Ok([]) -> {
          let _ = process.receive(woken, int.clamp(wait_ms, 0, collect_wait_ms))
          waiting(db, "pull", peer)
        }
        other -> other
      }
      registry.forget(listeners(), peer)
      found
    }
    found -> Ok(found)
  }
}

/// Keeps one collect call open to `peer` for as long as `related` holds,
/// admitting what it brings and acknowledging it on the next call; a
/// dropped connection is opened again with backoff.
pub fn collect_from(
  db: store.Store,
  peer: String,
  related: fn() -> Bool,
) -> Nil {
  start("collect " <> peer, fn() { collector(db, peer, related, None, [], 0) })
}

fn collector(
  db: store.Store,
  peer: String,
  related: fn() -> Bool,
  relay: Option(relays.Relay),
  acks: List(Ack),
  attempt: Int,
) -> Nil {
  use <- guard_related(related, relay)
  let wait = collect_wait_ms
  let called = {
    use relay <- result.try(case relay {
      Some(relay) -> Ok(relay)
      None -> relays.reach(peer, ssh.boot_wait_ms, relay_open_ms)
    })
    relays.call_json_within(
      relay,
      "POST",
      "/mail/forwarded/collect",
      json.to_string(
        json.object([
          #("origin", json.string(identity())),
          #("host", json.string(hostname())),
          #("acks", json.array(acks, ack_json)),
          #("wait_ms", json.int(wait)),
        ]),
      ),
      decode.field("letters", decode.list(wire_decoder()), decode.success),
      wait + 60_000,
    )
    |> result.map(fn(letters) { #(relay, letters) })
    |> result.map_error(fn(trouble) {
      relays.close(relay.port)
      trouble
    })
  }
  case called {
    Ok(#(relay, letters)) -> {
      let acks = admit(db, peer, relays.target_host(peer), letters)
      collector(db, peer, related, Some(relay), acks, 0)
    }
    Error(_) -> {
      let _ = pause(relays.backoff(attempt))
      collector(db, peer, related, None, acks, attempt + 1)
    }
  }
}

fn guard_related(
  related: fn() -> Bool,
  relay: Option(relays.Relay),
  next: fn() -> Nil,
) -> Nil {
  case related() {
    True -> next()
    False -> close(relay)
  }
}

// ---- wire -------------------------------------------------------------------

fn wire_json(letter: Wire) -> json.Json {
  json.object([
    #("id", json.string(letter.id)),
    #("recipient", json.string(letter.recipient)),
    #("sender", json.string(letter.sender)),
    #("sender_name", json.string(letter.sender_name)),
    #("kind", json.string(letter.kind)),
    #("body", json.string(letter.body)),
  ])
}

pub fn wire_decoder() -> decode.Decoder(Wire) {
  use id <- decode.field("id", decode.string)
  use recipient <- decode.field("recipient", decode.string)
  use sender <- decode.field("sender", decode.string)
  use sender_name <- decode.field("sender_name", decode.string)
  use kind <- decode.field("kind", decode.string)
  use body <- decode.field("body", decode.string)
  decode.success(Wire(id, recipient, sender, sender_name, kind, body))
}

pub fn ack_json(ack: Ack) -> json.Json {
  json.object([
    #("id", json.string(ack.id)),
    #("error", json.nullable(ack.error, json.string)),
    #("retry", json.bool(ack.retry)),
  ])
}

pub fn ack_decoder() -> decode.Decoder(Ack) {
  use id <- decode.field("id", decode.string)
  use error <- decode.field("error", decode.optional(decode.string))
  use retry <- decode.optional_field("retry", False, decode.bool)
  decode.success(Ack(id, error, retry))
}

pub fn wires_json(letters: List(Wire)) -> json.Json {
  json.array(letters, wire_json)
}

// ---- this daemon ------------------------------------------------------------

fn identity() -> String {
  transfers.identity(settings.home()) |> result.unwrap("")
}

fn log(outcome: Result(Nil, String)) -> Nil {
  case outcome {
    Ok(_) -> Nil
    Error(reason) -> io.println_error("forwarding: " <> reason)
  }
}

/// The table `albedo_forward_listeners`, from peer to the closure that wakes
/// its waiting collect call.
fn listeners() -> Registry(String, fn() -> Nil) {
  registry.new(atom.create("albedo_forward_listeners"))
}

/// This machine's name, without its domain.
pub fn hostname() -> String {
  let assert Ok(name) = gethostname()
  let name = charlist.to_string(name)
  case string.split_once(name, ".") {
    Ok(#(short, _)) -> short
    Error(Nil) -> name
  }
}

/// The global name of one worker (a daemon's pusher or collector),
/// `{albedo_forwarding, Name}`.
type WorkerName {
  AlbedoForwarding(name: String)
}

/// Runs `work` in a process registered as `name` unless one already runs.
fn start(name: String, work: fn() -> Nil) -> Nil {
  case global_whereis(AlbedoForwarding(name)) == undefined() {
    False -> Nil
    True -> {
      let _ =
        process.spawn_unlinked(fn() {
          case global_register(AlbedoForwarding(name), process.self()) {
            True -> work()
            False -> Nil
          }
        })
      Nil
    }
  }
}

/// Wakes the worker registered as `name`. False when none runs.
fn poke(name: String) -> Bool {
  let worker = global_whereis(AlbedoForwarding(name))
  case worker == undefined() {
    True -> False
    False -> {
      let _ = send_raw(unsafe_coerce(worker), poke_message())
      True
    }
  }
}

/// Waits `ms`, cut short by a poke, taking every poke already queued. True
/// when one came. A retry's wait is the peer's network time, so it is never
/// scaled.
fn pause(ms: Int) -> Bool {
  case process.selector_receive(pokes(), int.max(0, ms)) {
    Ok(Nil) -> {
      drain_pokes()
      True
    }
    Error(Nil) -> False
  }
}

fn drain_pokes() -> Nil {
  case process.selector_receive(pokes(), 0) {
    Ok(Nil) -> drain_pokes()
    Error(Nil) -> Nil
  }
}

/// `{albedo_forwarding, poke}`, the only message sent under that tag.
fn pokes() -> process.Selector(Nil) {
  process.new_selector()
  |> process.select_record(
    tag: atom.create("albedo_forwarding"),
    fields: 1,
    mapping: fn(_) { Nil },
  )
}

fn poke_message() -> #(atom.Atom, atom.Atom) {
  #(atom.create("albedo_forwarding"), atom.create("poke"))
}

fn undefined() -> Dynamic {
  atom.to_dynamic(atom.create("undefined"))
}

/// `global` has no Gleam library. `whereis_name` answers a pid or `undefined`.
@external(erlang, "global", "whereis_name")
fn global_whereis(name: WorkerName) -> Dynamic

/// `register_name` answers `yes` or `no`, which this reads as a Bool.
fn global_register(name: WorkerName, pid: process.Pid) -> Bool {
  register_name(name, pid) == atom.to_dynamic(atom.create("yes"))
}

@external(erlang, "global", "register_name")
fn register_name(name: WorkerName, pid: process.Pid) -> Dynamic

@external(erlang, "erlang", "send")
fn send_raw(pid: process.Pid, message: message) -> message

@external(erlang, "gleam_stdlib", "identity")
fn unsafe_coerce(value: Dynamic) -> a

@external(erlang, "inet", "gethostname")
fn gethostname() -> Result(charlist.Charlist, Dynamic)
