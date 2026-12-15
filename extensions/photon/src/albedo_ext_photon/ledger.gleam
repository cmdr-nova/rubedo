//// The checkpoint and the corresponding session input commit together.

import albedo_bytes/ids
import albedo_bytes/scalars
import albedo_ext_photon/generated/sql/ledger_sql
import albedo_sdk/image
import albedo_sdk/input
import albedo_sdk/letter
import albedo_sdk/mail
import albedo_sdk/selection
import albedo_sdk/storage
import albedo_sqlite
import gleam/bool
import gleam/dynamic/decode
import gleam/int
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

/// What one event of Photon's log brings the session.
pub type Event {
  /// A text from the paired sender.
  Received(Text)
  /// A text from the paired sender that cannot be admitted: the helper could
  /// not fit it in an output line, or its GUID is over `max_guid_bytes`. The
  /// session gets `lost` in its place, so the event is still acknowledged.
  Lost
}

/// The longest message GUID the ledger admits. Photon's GUIDs are far
/// shorter. The bound keeps the GUID in a body's prefix from crowding out
/// the notes after it, and the helper sends a longer one as `Lost`.
pub const max_guid_bytes = 256

/// The longest text the helper sends whole. The rest of the inbox's body
/// limit holds the body's prefix, with its GUID, and the ledger's own notes.
pub fn max_text_bytes() -> Int {
  input.max_body_bytes - 4096
}

/// What the session receives in place of a `Lost` text.
pub const lost =
  "[An iMessage could not be received: it was too large or malformed.]"

pub const tables = [
  "photon_checkpoints", "photon_messages", "photon_replies", "photon_outbox",
  "photon_pending_reads", "photon_reactions", "photon_sends", "photon_pairing",
]

pub fn initialise(
  db: storage.Storage,
  inbox: input.Inbox,
) -> Result(Nil, String) {
  use _ <- result.try(inbox.initialise(db))
  use conn <- storage.writing(db)
  use <- storage.transaction(conn)
  use _ <- result.try(ledger_sql.initialise_schema(db: conn))
  use _ <- result.try(ledger_sql.add_reply_kind(db: conn))
  ledger_sql.add_send_kind(db: conn) |> result.replace(Nil)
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

/// The pairing as SQLite orders it: what the manager last published from
/// `photon.json`, and its generation. `photon.json` changes outside SQLite,
/// so a transaction that compared an event with the file could commit after
/// the file had moved on. Each helper is started under one generation, and
/// a write for it commits only while that generation is still published.
pub type Published {
  Published(generation: Int, pair: Option(Pair))
}

/// Publishes `pair`, or no pairing, under a new generation, unless it is
/// already the published pairing. Answers the generation it holds.
pub fn publish_pairing(
  db: storage.Storage,
  pair: Option(Pair),
) -> Result(Int, String) {
  use conn <- storage.writing(db)
  use <- storage.transaction(conn)
  publish_pairing_in(conn, pair)
}

@internal
pub fn publish_pairing_in(
  conn: sqlight.Connection,
  pair: Option(Pair),
) -> Result(Int, String) {
  use current <- result.try(published_in(conn))
  case current {
    Some(Published(generation, published)) if published == pair -> Ok(generation)
    _ ->
      ledger_sql.publish_pairing(
        db: conn,
        session: option.map(pair, fn(pair) { pair.session }),
        server: option.map(pair, fn(pair) { pair.server }),
        recipient: option.map(pair, fn(pair) { pair.recipient }),
      )
      |> albedo_sqlite.first("Photon pairing was not published")
  }
}

fn published_in(conn: sqlight.Connection) -> Result(Option(Published), String) {
  use rows <- result.map(ledger_sql.pairing(db: conn))
  case rows {
    [row, ..] -> {
      let pair = case row.session, row.server, row.recipient {
        Some(session), Some(server), Some(recipient) ->
          Some(Pair(session, server, recipient))
        _, _, _ -> None
      }
      Some(Published(row.generation, pair))
    }
    [] -> None
  }
}

/// Whether `generation` still publishes `pair`, read in the caller's
/// transaction.
fn current_in(
  conn: sqlight.Connection,
  pair: Pair,
  generation: Int,
) -> Result(Bool, String) {
  use current <- result.map(published_in(conn))
  current == Some(Published(generation, Some(pair)))
}

fn require_active(
  db: storage.Storage,
  conn: sqlight.Connection,
  pair: Pair,
) -> Result(Nil, String) {
  use <- bool.guard(
    when: !selection.deliverable_in(db, conn, pair.session, "photon"),
    return: Error("the paired session is not active on this daemon"),
  )
  Ok(Nil)
}

/// The note an event's text starts with when an image did not decode.
pub const undecodable = "[An image attachment could not be decoded.]"

/// Records one event of `pair`'s chat, from the helper started under
/// `generation`: posts its text and advances the cursor in one transaction.
/// The transaction first checks that `generation` still publishes `pair`, so
/// a re-pairing published before it commits refuses the event, and one
/// published after it waits for it. Answers `False` when it refused, having
/// recorded nothing, so the caller must not acknowledge the event.
pub fn receive_event(
  db: storage.Storage,
  inbox: input.Inbox,
  pair: Pair,
  generation: Int,
  sequence: Int,
  message: Option(Event),
) -> Result(Bool, String) {
  use conn <- storage.writing(db)
  use <- storage.transaction(conn)
  use current <- result.try(current_in(conn, pair, generation))
  use <- bool.guard(!current, Ok(False))
  use _ <- result.try(require_active(db, conn, pair))
  use _ <- result.try(case message {
    None -> Ok(Nil)
    Some(Received(text)) ->
      case string.code_unit_size(text.guid) <= max_guid_bytes {
        True -> admit(conn, inbox, pair, text)
        False -> note_lost(conn, inbox, pair, sequence)
      }
    Some(Lost) -> note_lost(conn, inbox, pair, sequence)
  })
  ledger_sql.advance_checkpoint(
    db: conn,
    session: pair.session,
    server: pair.server,
    recipient: pair.recipient,
    sequence: sequence,
  )
  |> result.replace(True)
}

fn admit(
  conn: sqlight.Connection,
  inbox: input.Inbox,
  pair: Pair,
  text: Text,
) -> Result(Nil, String) {
  let key = letter_key(pair, text.guid)
  let images = list.filter_map(text.images, image.from_base64)
  // The note goes first: `bounded_body` cuts the end of a long text.
  let caption = case list.length(images) == list.length(text.images) {
    True -> text.text
    False if text.text == "" -> undecodable
    False -> undecodable <> "\n" <> text.text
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
          input.ImageEvent(pair.session, "photon", key, body, display, images),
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

/// Keyed by the event's sequence, which replay keeps, so a replayed loss
/// posts no second note. The key names no GUID, so nothing can answer it.
fn note_lost(
  conn: sqlight.Connection,
  inbox: input.Inbox,
  pair: Pair,
  sequence: Int,
) -> Result(Nil, String) {
  let key =
    json.to_string(json.array(
      [
        "photon-lost",
        pair.session,
        pair.server,
        pair.recipient,
        int.to_string(sequence),
      ],
      json.string,
    ))
  inbox.post_in(
    conn,
    input.Input(
      pair.session,
      input.Outside("photon"),
      letter.Event,
      "iMessage: " <> lost,
      lost,
      letter.Alone,
      input.Once(key),
    ),
  )
  |> result.map_error(input.refused_text)
  |> result.replace(Nil)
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

/// Consumes one queued reply and reserves it in the same transaction, for the
/// helper started under `generation`. A daemon crash before that commit
/// retains the queued reply. After the commit any missing receipt is
/// uncertain and cannot authorize another send. Nothing is claimed once
/// another pairing is published: the reply stays queued for its own chat.
pub fn claim_queued(
  db: storage.Storage,
  pair: Pair,
  generation: Int,
) -> Result(Option(#(String, String)), String) {
  use queued <- result.try(storage.reading(db, queued_in(_, pair)))
  use <- bool.guard(queued == [], Ok(None))
  use conn <- storage.writing(db)
  use <- storage.transaction(conn)
  use current <- result.try(current_in(conn, pair, generation))
  use <- bool.guard(!current, Ok(None))
  use _ <- result.try(require_active(db, conn, pair))
  use queued <- result.try(queued_in(conn, pair))
  case queued {
    [ledger_sql.QueuedInRow(guid:, text:)] -> {
      use reserved <- result.try(reserve_in(conn, pair, guid, TextContent(text)))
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

@internal
pub fn bounded_body(body: String) -> String {
  use <- bool.guard(
    when: string.code_unit_size(body) <= input.max_body_bytes,
    return: body,
  )
  let suffix = "\n[iMessage text truncated]"
  scalars.take_bytes(body, input.max_body_bytes - string.code_unit_size(suffix))
  <> suffix
}

/// Outbound message payload identity stored in the ledger. Attachments record
/// only a compact fingerprint (filename, SHA-256, byte size, audio flag),
/// never file bytes.
pub type Content {
  TextContent(text: String)
  AttachmentContent(filename: String, sha256: String, size: Int, audio: Bool)
}

fn content_record(content: Content) -> #(String, String) {
  case content {
    TextContent(text:) -> #("text", text)
    AttachmentContent(filename:, sha256:, size:, audio:) -> #(
      "attachment",
      json.to_string(
        json.object([
          #("filename", json.string(filename)),
          #("sha256", json.string(sha256)),
          #("size", json.int(size)),
          #("audio", json.bool(audio)),
        ]),
      ),
    )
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
  content: Content,
) -> Result(Reply, String) {
  use conn <- storage.writing(db)
  use <- storage.transaction(conn)
  use _ <- result.try(require_active(db, conn, pair))
  use reserved <- result.try(reserve_in(conn, pair, guid, content))
  case reserved {
    True -> Ok(Send)
    False ->
      previous_reply(
        conn,
        pair,
        guid,
        content,
        "unknown message reference for this pairing",
      )
      |> result.map(AlreadySent)
  }
}

fn reserve_in(
  conn: sqlight.Connection,
  pair: Pair,
  guid: String,
  content: Content,
) -> Result(Bool, String) {
  let #(kind, text) = content_record(content)
  ledger_sql.reserve_reply(
    db: conn,
    session: pair.session,
    server: pair.server,
    recipient: pair.recipient,
    guid: guid,
    kind: kind,
    text: text,
  )
  |> result.map(fn(rows) { rows != [] })
}

fn previous_reply(
  conn: sqlight.Connection,
  pair: Pair,
  guid: String,
  content: Content,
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
  let #(kind, text) = content_record(content)
  let same = previous.kind == kind && previous.text == text
  case same, previous.sent_guid {
    False, _ ->
      Error(
        "another reply was already reserved for this message; use photon.send(text) or photon.send_file(file) to send another message to the paired chat",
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
  content: Content,
  offline: String,
) -> Result(String, String) {
  use conn <- storage.reading(db)
  previous_reply(conn, pair, guid, content, offline)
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
/// `Some`, repeating the same key and content returns its stored receipt, while
/// different content or an uncertain prior send is refused. When `key` is
/// `None`, a fresh reservation is created.
pub fn reserve_send(
  db: storage.Storage,
  pair: Pair,
  key: Option(String),
  content: Content,
) -> Result(SendReservation, String) {
  let send_key = case key {
    Some(value) -> keyed_send(value)
    None -> "auto:" <> ids.random_hex(16)
  }
  let client_id = "albedo-photon-send-" <> ids.random_hex(16)
  let #(kind, text) = content_record(content)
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
    kind: kind,
    text: text,
  ))
  case rows {
    [_, ..] -> Ok(SendMessage(send_key, client_id))
    [] ->
      previous_send(
        conn,
        pair,
        send_key,
        content,
        "could not reserve outbound iMessage",
      )
      |> result.map(SendAlreadySent)
  }
}

fn previous_send(
  conn: sqlight.Connection,
  pair: Pair,
  send_key: String,
  content: Content,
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
  let #(kind, text) = content_record(content)
  let same = previous.kind == kind && previous.text == text
  case same, previous.sent_guid {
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
  content: Content,
  offline: String,
) -> Result(String, String) {
  use conn <- storage.reading(db)
  previous_send(conn, pair, keyed_send(key), content, offline)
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
