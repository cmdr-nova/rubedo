//// The checkpoint and the corresponding session input commit together.

import albedo_bytes/ids
import albedo_ext_photon/generated/sql/ledger_sql
import albedo_sdk/image
import albedo_sdk/input
import albedo_sdk/letter
import albedo_sdk/mail
import albedo_sdk/session_info
import albedo_sdk/sessions
import albedo_sdk/storage
import albedo_sqlite
import gleam/bit_array
import gleam/bool
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

pub type Pair {
  Pair(session: String, server: String, recipient: String)
}

pub type Text {
  Text(guid: String, text: String, images: List(String))
}

pub const tables = [
  "photon_checkpoints", "photon_messages", "photon_replies", "photon_outbox",
  "photon_pending_reads", "photon_reactions", "photon_sends",
]

pub fn initialise(
  db: storage.Storage,
  inbox: input.Inbox,
) -> Result(Nil, String) {
  use _ <- result.try(inbox.initialise(db))
  storage.query(db, ledger_sql.initialise_schema(db: _))
}

pub fn forget(db: sqlight.Connection, session: String) -> Result(Nil, String) {
  list.try_each(
    [
      ledger_sql.delete_checkpoints,
      ledger_sql.delete_messages,
      ledger_sql.delete_replies,
      ledger_sql.delete_outbox,
      ledger_sql.delete_pending_reads,
      ledger_sql.delete_reactions,
      ledger_sql.delete_sends,
    ],
    fn(delete) { delete(db, session) },
  )
}

pub fn cursor(db: storage.Storage, pair: Pair) -> Result(Option(Int), String) {
  storage.reading(db, ledger_sql.cursor(
    db: _,
    session: pair.session,
    server: pair.server,
    recipient: pair.recipient,
  ))
  |> albedo_sqlite.optional_first
}

/// A moved, importing, or deleted session cannot receive or send through
/// this daemon's pairing. Check again under the writer before every claim.
pub fn active(db: storage.Storage, pair: Pair) -> Bool {
  sessions.standing(db, pair.session)
  == Ok(Some(session_info.Standing(False, False)))
}

fn require_active(
  db: storage.Storage,
  conn: sqlight.Connection,
  pair: Pair,
) -> Result(Nil, String) {
  use standing <- result.try(sessions.standing_in(db, conn, pair.session))
  case standing {
    Some(session_info.Standing(False, False)) -> Ok(Nil)
    _ -> Error("the paired session is not active on this daemon")
  }
}

pub fn receive_event(
  db: storage.Storage,
  inbox: input.Inbox,
  pair: Pair,
  sequence: Int,
  message: Option(Text),
) -> Result(Nil, String) {
  use conn <- storage.writing(db)
  use <- storage.transaction(conn)
  use _ <- result.try(require_active(db, conn, pair))
  use _ <- result.try(case message {
    None -> Ok(Nil)
    Some(text) -> {
      let key = letter_key(pair, text.guid)
      let images = list.filter_map(text.images, image.from_base64)
      let caption = case list.length(images) == list.length(text.images) {
        True -> text.text
        False -> text.text <> "\n[An image attachment could not be decoded.]"
      }
      let body = bounded_body("iMessage [" <> text.guid <> "]: " <> caption)
      let display = bounded_body(caption)
      use _ <- result.try(
        case images {
          [] ->
            inbox.post_in(
              conn,
              input.Input(
                pair.session,
                input.Outside("photon"),
                letter.Event,
                body,
                display,
                letter.Alone,
                input.Once(key),
              ),
            )
          _ ->
            inbox.post_image_event_in(
              conn,
              input.ImageEvent(
                pair.session,
                "photon",
                key,
                body,
                display,
                images,
              ),
            )
        }
        |> result.map_error(input.refused_text),
      )
      use inserted <- result.try(ledger_sql.insert_message_receipt(
        db: conn,
        session: pair.session,
        server: pair.server,
        recipient: pair.recipient,
        guid: text.guid,
      ))
      use <- bool.guard(inserted == [], Ok(Nil))
      ledger_sql.upsert_pending_read(
        db: conn,
        session: pair.session,
        server: pair.server,
        recipient: pair.recipient,
        key: key,
      )
    }
  })
  ledger_sql.advance_checkpoint(
    db: conn,
    session: pair.session,
    server: pair.server,
    recipient: pair.recipient,
    sequence: sequence,
  )
}

/// Photon marks a whole chat read. Wait until the newest received text has
/// left the session inbox, including when earlier texts are already in a turn.
pub fn take_read(db: storage.Storage, pair: Pair) -> Result(Bool, String) {
  let pending = {
    use conn <- storage.reading(db)
    use ids <- result.try(ledger_sql.read_pending_letter(
      db: conn,
      session: pair.session,
      server: pair.server,
      recipient: pair.recipient,
    ))
    use states <- result.map(mail.statuses_in(db, conn, ids))
    case states {
      [status] if status.delivered_at != None -> Some(status.id)
      _ -> None
    }
  }
  use pending <- result.try(pending)
  case pending {
    None -> Ok(False)
    Some(id) -> {
      use conn <- storage.writing(db)
      use rows <- result.map(ledger_sql.delete_pending_letter(
        db: conn,
        session: pair.session,
        server: pair.server,
        recipient: pair.recipient,
        id: id,
      ))
      rows != []
    }
  }
}

fn letter_key(pair: Pair, guid: String) -> String {
  json.to_string(json.array(
    ["photon", pair.session, pair.server, pair.recipient, guid],
    json.string,
  ))
}

/// The received message an inbox letter of this pairing delivers.
pub fn letter_guid(pair: Pair, letter_id: String) -> Option(String) {
  case json.parse(letter_id, decode.list(decode.string)) {
    Ok(["photon", session, server, recipient, guid])
      if session == pair.session
      && server == pair.server
      && recipient == pair.recipient
    -> Some(guid)
    _ -> None
  }
}

/// Whether the running turn's reply reached Photon and whether this pairing
/// has any queued automatic answer, independent of which turn is running.
pub fn reply_state(
  db: storage.Storage,
  pair: Pair,
  answering: Option(String),
) -> Result(#(Bool, Bool), String) {
  storage.reading(db, ledger_sql.reply_state(
    db: _,
    session: pair.session,
    server: pair.server,
    recipient: pair.recipient,
    guid: answering,
  ))
  |> result.map(fn(rows) {
    case rows {
      [row, ..] -> #(row.sent != 0, row.queued != 0)
      [] -> #(False, False)
    }
  })
}

/// Called inside the turn completion transaction. The inbox row ID is trusted
/// turn metadata and must match a message received by this exact pairing.
pub fn enqueue_answer(
  conn: sqlight.Connection,
  session: String,
  letter_id: String,
  text: String,
) -> Result(Nil, String) {
  case json.parse(letter_id, decode.list(decode.string)) {
    Ok(["photon", addressed, server, recipient, guid]) if addressed == session -> {
      let pair = Pair(session, server, recipient)
      ledger_sql.enqueue_answer(
        db: conn,
        text: text,
        session: pair.session,
        server: pair.server,
        recipient: pair.recipient,
        guid: guid,
      )
    }
    _ -> Ok(Nil)
  }
}

fn queued_in(
  conn: sqlight.Connection,
  pair: Pair,
) -> Result(List(ledger_sql.QueuedInRow), String) {
  ledger_sql.queued_in(
    db: conn,
    session: pair.session,
    server: pair.server,
    recipient: pair.recipient,
  )
}

/// Consumes one queued reply and reserves it in the same transaction. A daemon
/// crash before that commit retains the queued reply. After the commit any
/// missing receipt is uncertain and cannot authorize another send.
pub fn claim_queued(
  db: storage.Storage,
  pair: Pair,
) -> Result(Option(#(String, String)), String) {
  use queued <- result.try(storage.reading(db, queued_in(_, pair)))
  use <- bool.guard(queued == [], Ok(None))
  use conn <- storage.writing(db)
  use <- storage.transaction(conn)
  use _ <- result.try(require_active(db, conn, pair))
  use queued <- result.try(queued_in(conn, pair))
  case queued {
    [ledger_sql.QueuedInRow(guid:, text:)] -> {
      use reserved <- result.try(reserve_in(conn, pair, guid, text))
      use _ <- result.try(ledger_sql.delete_queued(
        db: conn,
        session: pair.session,
        server: pair.server,
        recipient: pair.recipient,
        guid: guid,
      ))
      case reserved {
        True -> Ok(Some(#(guid, text)))
        False -> Ok(None)
      }
    }
    _ -> Ok(None)
  }
}

// A prefix can end inside a multibyte code point. Remove only that suffix.
fn valid_prefix(bytes: BitArray, size: Int) -> String {
  case bytes {
    <<prefix:bytes-size(size), _:bytes>> ->
      case bit_array.to_string(prefix) {
        Ok(text) -> text
        Error(_) -> valid_prefix(bytes, size - 1)
      }
    _ -> ""
  }
}

fn bounded_body(body: String) -> String {
  case string.byte_size(body) <= input.max_body_bytes {
    True -> body
    False -> {
      let suffix = "\n[iMessage text truncated]"
      valid_prefix(
        bit_array.from_string(body),
        input.max_body_bytes - string.byte_size(suffix),
      )
      <> suffix
    }
  }
}

pub type Reply {
  Send
  AlreadySent(String)
}

/// Reserve the single reply before sending. A NULL receipt can mean that
/// the provider accepted the message before the daemon stopped.
pub fn reserve_reply(
  db: storage.Storage,
  pair: Pair,
  guid: String,
  text: String,
) -> Result(Reply, String) {
  use conn <- storage.writing(db)
  use <- storage.transaction(conn)
  use _ <- result.try(require_active(db, conn, pair))
  use reserved <- result.try(reserve_in(conn, pair, guid, text))
  case reserved {
    True -> Ok(Send)
    False ->
      previous_reply(
        conn,
        pair,
        guid,
        text,
        "unknown message reference for this pairing",
      )
      |> result.map(AlreadySent)
  }
}

fn reserve_in(
  conn: sqlight.Connection,
  pair: Pair,
  guid: String,
  text: String,
) -> Result(Bool, String) {
  ledger_sql.reserve_reply(
    db: conn,
    session: pair.session,
    server: pair.server,
    recipient: pair.recipient,
    guid: guid,
    text: text,
  )
  |> result.map(fn(rows) { rows != [] })
}

fn previous_reply(
  conn: sqlight.Connection,
  pair: Pair,
  guid: String,
  text: String,
  missing: String,
) -> Result(String, String) {
  use previous <- result.try(
    ledger_sql.previous_reply(
      db: conn,
      session: pair.session,
      server: pair.server,
      recipient: pair.recipient,
      guid: guid,
    )
    |> albedo_sqlite.first(missing: missing),
  )
  let prior = previous.text
  let sent = previous.sent_guid
  case prior == text, sent {
    False, _ ->
      Error(
        "another reply was already reserved for this message; use photon.send(text) to send another message to the paired chat",
      )
    True, Some(sent) -> Ok(sent)
    True, None ->
      Error(
        "the previous reply is in progress or its delivery is uncertain; check Messages",
      )
  }
}

pub fn offline_receipt(
  db: storage.Storage,
  pair: Pair,
  guid: String,
  text: String,
  offline: String,
) -> Result(String, String) {
  use conn <- storage.reading(db)
  previous_reply(conn, pair, guid, text, offline)
}

pub fn release_refused(
  db: storage.Storage,
  pair: Pair,
  guid: String,
) -> Result(Nil, String) {
  storage.writing(db, ledger_sql.release_refused(
    db: _,
    session: pair.session,
    server: pair.server,
    recipient: pair.recipient,
    guid: guid,
  ))
}

pub fn record_sent(
  db: storage.Storage,
  pair: Pair,
  guid: String,
  sent: String,
) -> Result(String, String) {
  storage.writing(db, ledger_sql.record_sent(
    db: _,
    sent: Some(sent),
    session: pair.session,
    server: pair.server,
    recipient: pair.recipient,
    guid: guid,
  ))
  |> result.replace(sent)
}

// Keep the reservation across helper and daemon restarts, including loss of the
// provider response. Both the per-message limit and the cooldown use one write.
pub fn reserve_reaction(
  db: storage.Storage,
  pair: Pair,
  guid: String,
) -> Result(Nil, String) {
  use conn <- storage.writing(db)
  use <- storage.transaction(conn)
  use _ <- result.try(require_active(db, conn, pair))
  use rows <- result.try(ledger_sql.reserve_reaction(
    db: conn,
    session: pair.session,
    server: pair.server,
    recipient: pair.recipient,
    guid: guid,
  ))
  case rows {
    [] ->
      Error(
        "Tapback skipped: message reference is unknown, already reacted to, or the chat is on cooldown",
      )
    _ -> Ok(Nil)
  }
}

pub type SendReservation {
  SendMessage(send_key: String, client_id: String)
  SendAlreadySent(String)
}

fn keyed_send(key: String) -> String {
  "key:" <> key
}

/// Reserve an unsolicited outbound send before calling Photon. When `key` is
/// `Some`, repeating the same key and text returns its stored receipt, while
/// a different text or an uncertain prior send is refused. When `key` is
/// `None`, a fresh reservation is created.
pub fn reserve_send(
  db: storage.Storage,
  pair: Pair,
  key: Option(String),
  text: String,
) -> Result(SendReservation, String) {
  let send_key = case key {
    Some(value) -> keyed_send(value)
    None -> "auto:" <> ids.random_hex(16)
  }
  let client_id = "albedo-photon-send-" <> ids.random_hex(16)
  use conn <- storage.writing(db)
  use <- storage.transaction(conn)
  use _ <- result.try(require_active(db, conn, pair))
  use rows <- result.try(ledger_sql.reserve_send(
    db: conn,
    session: pair.session,
    server: pair.server,
    recipient: pair.recipient,
    send_key: send_key,
    client_id: client_id,
    text: text,
  ))
  case rows {
    [_, ..] -> Ok(SendMessage(send_key, client_id))
    [] ->
      previous_send(
        conn,
        pair,
        send_key,
        text,
        "could not reserve outbound iMessage",
      )
      |> result.map(SendAlreadySent)
  }
}

fn previous_send(
  conn: sqlight.Connection,
  pair: Pair,
  send_key: String,
  text: String,
  missing: String,
) -> Result(String, String) {
  use previous <- result.try(
    ledger_sql.previous_send(
      db: conn,
      session: pair.session,
      server: pair.server,
      recipient: pair.recipient,
      send_key: send_key,
    )
    |> albedo_sqlite.first(missing: missing),
  )
  case previous.text == text, previous.sent_guid {
    False, _ -> Error("another message was already reserved for this key")
    True, Some(sent) -> Ok(sent)
    True, None ->
      Error(
        "the previous message is in progress or its delivery is uncertain; check Messages",
      )
  }
}

pub fn offline_send_receipt(
  db: storage.Storage,
  pair: Pair,
  key: String,
  text: String,
  offline: String,
) -> Result(String, String) {
  use conn <- storage.reading(db)
  previous_send(conn, pair, keyed_send(key), text, offline)
}

pub fn release_refused_send(
  db: storage.Storage,
  pair: Pair,
  send_key: String,
) -> Result(Nil, String) {
  storage.writing(db, ledger_sql.release_refused_send(
    db: _,
    session: pair.session,
    server: pair.server,
    recipient: pair.recipient,
    send_key: send_key,
  ))
}

pub fn record_send_sent(
  db: storage.Storage,
  pair: Pair,
  send_key: String,
  sent: String,
) -> Result(String, String) {
  storage.writing(db, ledger_sql.record_send_sent(
    db: _,
    sent: Some(sent),
    session: pair.session,
    server: pair.server,
    recipient: pair.recipient,
    send_key: send_key,
  ))
  |> result.replace(sent)
}
