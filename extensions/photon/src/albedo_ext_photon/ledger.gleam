//// The checkpoint and the corresponding session input commit together.

import albedo_sdk/image
import albedo_sdk/input
import albedo_sdk/letter
import albedo_sdk/mail
import albedo_sdk/session_info
import albedo_sdk/sessions
import albedo_sdk/storage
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
  "photon_pending_reads", "photon_reactions",
]

pub fn initialise(
  db: storage.Storage,
  inbox: input.Inbox,
) -> Result(Nil, String) {
  use _ <- result.try(inbox.initialise(db))
  storage.query(db, storage.exec(
    _,
    "
    CREATE TABLE IF NOT EXISTS photon_checkpoints (
      session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
      server TEXT NOT NULL, recipient TEXT NOT NULL, sequence INTEGER NOT NULL,
      PRIMARY KEY (session, server, recipient));
    CREATE TABLE IF NOT EXISTS photon_messages (
      session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
      server TEXT NOT NULL, recipient TEXT NOT NULL, guid TEXT NOT NULL,
      PRIMARY KEY (session, server, recipient, guid));
    CREATE TABLE IF NOT EXISTS photon_replies (
      session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
      server TEXT NOT NULL, recipient TEXT NOT NULL, guid TEXT NOT NULL,
      text TEXT NOT NULL, sent_guid TEXT,
      PRIMARY KEY (session, server, recipient, guid));
    CREATE TABLE IF NOT EXISTS photon_reactions (
      session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
      server TEXT NOT NULL, recipient TEXT NOT NULL, guid TEXT NOT NULL,
      attempted_at INTEGER NOT NULL,
      PRIMARY KEY (session, server, recipient, guid));
    CREATE INDEX IF NOT EXISTS photon_reactions_recent
      ON photon_reactions(session, server, recipient, attempted_at);
    CREATE TABLE IF NOT EXISTS photon_pending_reads (
      session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
      server TEXT NOT NULL, recipient TEXT NOT NULL, letter_id TEXT NOT NULL,
      PRIMARY KEY (session, server, recipient));
    CREATE TABLE IF NOT EXISTS photon_outbox (
      session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
      server TEXT NOT NULL, recipient TEXT NOT NULL, guid TEXT NOT NULL,
      text TEXT NOT NULL,
      PRIMARY KEY (session, server, recipient, guid));",
  ))
}

fn keys(pair: Pair) -> List(sqlight.Value) {
  [
    sqlight.text(pair.session),
    sqlight.text(pair.server),
    sqlight.text(pair.recipient),
  ]
}

pub fn cursor(db: storage.Storage, pair: Pair) -> Result(Option(Int), String) {
  storage.read(
    db,
    "SELECT sequence FROM photon_checkpoints WHERE session=? AND server=? AND recipient=?",
    keys(pair),
    decode.at([0], decode.int),
  )
  |> result.map(fn(rows) { list.first(rows) |> option.from_result })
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
      use inserted <- result.try(storage.rows(
        conn,
        "INSERT INTO photon_messages (session,server,recipient,guid) VALUES(?,?,?,?) ON CONFLICT DO NOTHING RETURNING 1",
        list.append(keys(pair), [sqlight.text(text.guid)]),
        decode.at([0], decode.int),
      ))
      use <- bool.guard(inserted == [], Ok(Nil))
      storage.run(
        conn,
        "INSERT INTO photon_pending_reads(session,server,recipient,letter_id) VALUES(?,?,?,?)
         ON CONFLICT(session,server,recipient) DO UPDATE SET letter_id=excluded.letter_id",
        list.append(keys(pair), [sqlight.text(key)]),
      )
    }
  })
  storage.run(
    conn,
    "INSERT INTO photon_checkpoints (session,server,recipient,sequence) VALUES(?,?,?,?) ON CONFLICT (session,server,recipient) DO UPDATE SET sequence=max(sequence,excluded.sequence)",
    list.append(keys(pair), [sqlight.int(sequence)]),
  )
}

/// Photon marks a whole chat read. Wait until the newest received text has
/// left the session inbox, including when earlier texts are already in a turn.
pub fn take_read(db: storage.Storage, pair: Pair) -> Result(Bool, String) {
  let pending = {
    use conn <- storage.reading(db)
    use ids <- result.try(storage.rows(
      conn,
      "SELECT letter_id FROM photon_pending_reads WHERE session=? AND server=? AND recipient=?",
      keys(pair),
      decode.at([0], decode.string),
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
      use rows <- result.map(storage.rows(
        conn,
        "DELETE FROM photon_pending_reads WHERE session=? AND server=? AND recipient=? AND letter_id=? RETURNING 1",
        list.append(keys(pair), [sqlight.text(id)]),
        decode.at([0], decode.int),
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
  let guid = case answering {
    Some(guid) -> sqlight.text(guid)
    None -> sqlight.null()
  }
  storage.read(
    db,
    "SELECT
      EXISTS (SELECT 1 FROM photon_replies
        WHERE session=?1 AND server=?2 AND recipient=?3 AND guid=?4
        AND sent_guid IS NOT NULL),
      EXISTS (SELECT 1 FROM photon_outbox
        WHERE session=?1 AND server=?2 AND recipient=?3)",
    list.append(keys(pair), [guid]),
    {
      use sent <- decode.field(0, sqlight.decode_bool())
      use queued <- decode.field(1, sqlight.decode_bool())
      decode.success(#(sent, queued))
    },
  )
  |> result.map(fn(rows) { list.first(rows) |> result.unwrap(#(False, False)) })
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
      storage.run(
        conn,
        "INSERT INTO photon_outbox (session,server,recipient,guid,text)
         SELECT session,server,recipient,guid,?5 FROM photon_messages
          WHERE session=?1 AND server=?2 AND recipient=?3 AND guid=?4
          AND NOT EXISTS (
           SELECT 1 FROM photon_replies r
            WHERE r.session=?1 AND r.server=?2 AND r.recipient=?3 AND r.guid=?4
          )
         ON CONFLICT DO NOTHING",
        list.append(keys(pair), [sqlight.text(guid), sqlight.text(text)]),
      )
    }
    _ -> Ok(Nil)
  }
}

fn queued_in(
  conn: sqlight.Connection,
  pair: Pair,
) -> Result(List(#(String, String)), String) {
  storage.rows(
    conn,
    "SELECT guid,text FROM photon_outbox
      WHERE session=? AND server=? AND recipient=? ORDER BY rowid LIMIT 1",
    keys(pair),
    {
      use guid <- decode.field(0, decode.string)
      use text <- decode.field(1, decode.string)
      decode.success(#(guid, text))
    },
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
    [#(guid, text)] -> {
      let key = list.append(keys(pair), [sqlight.text(guid)])
      use reserved <- result.try(reserve_in(conn, key, text))
      use _ <- result.try(storage.run(
        conn,
        "DELETE FROM photon_outbox WHERE session=? AND server=? AND recipient=? AND guid=?",
        key,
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
  let key = list.append(keys(pair), [sqlight.text(guid)])
  use conn <- storage.writing(db)
  use <- storage.transaction(conn)
  use _ <- result.try(require_active(db, conn, pair))
  use reserved <- result.try(reserve_in(conn, key, text))
  case reserved {
    True -> Ok(Send)
    False ->
      previous_reply(
        conn,
        key,
        text,
        "unknown message reference for this pairing",
      )
      |> result.map(AlreadySent)
  }
}

fn reserve_in(
  conn: sqlight.Connection,
  key: List(sqlight.Value),
  text: String,
) -> Result(Bool, String) {
  use rows <- result.map(storage.rows(
    conn,
    "INSERT INTO photon_replies(session,server,recipient,guid,text)
     SELECT session,server,recipient,guid,?5 FROM photon_messages
      WHERE session=?1 AND server=?2 AND recipient=?3 AND guid=?4
     ON CONFLICT DO NOTHING RETURNING 1",
    list.append(key, [sqlight.text(text)]),
    decode.at([0], decode.int),
  ))
  rows != []
}

fn previous_reply(
  conn: sqlight.Connection,
  key: List(sqlight.Value),
  text: String,
  missing: String,
) -> Result(String, String) {
  use #(prior, sent) <- result.try(storage.one(
    conn,
    "SELECT text,sent_guid FROM photon_replies WHERE session=? AND server=? AND recipient=? AND guid=?",
    key,
    {
      use prior <- decode.field(0, decode.string)
      use sent <- decode.field(1, decode.optional(decode.string))
      decode.success(#(prior, sent))
    },
    missing,
  ))
  case prior == text, sent {
    False, _ -> Error("another reply was already reserved for this message")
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
  previous_reply(
    conn,
    list.append(keys(pair), [sqlight.text(guid)]),
    text,
    offline,
  )
}

pub fn release_refused(
  db: storage.Storage,
  pair: Pair,
  guid: String,
) -> Result(Nil, String) {
  storage.write(
    db,
    "DELETE FROM photon_replies WHERE session=? AND server=? AND recipient=? AND guid=? AND sent_guid IS NULL",
    list.append(keys(pair), [sqlight.text(guid)]),
  )
}

pub fn record_sent(
  db: storage.Storage,
  pair: Pair,
  guid: String,
  sent: String,
) -> Result(String, String) {
  storage.write(
    db,
    "UPDATE photon_replies SET sent_guid=?5 WHERE session=?1 AND server=?2 AND recipient=?3 AND guid=?4",
    list.append(keys(pair), [sqlight.text(guid), sqlight.text(sent)]),
  )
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
  use rows <- result.try(storage.rows(
    conn,
    "INSERT INTO photon_reactions(session,server,recipient,guid,attempted_at)
     SELECT session,server,recipient,guid,unixepoch() FROM photon_messages
      WHERE session=?1 AND server=?2 AND recipient=?3 AND guid=?4
        AND NOT EXISTS (
          SELECT 1 FROM photon_reactions
           WHERE session=?1 AND server=?2 AND recipient=?3
             AND attempted_at > unixepoch() - 60
        )
     ON CONFLICT DO NOTHING RETURNING 1",
    list.append(keys(pair), [sqlight.text(guid)]),
    decode.at([0], decode.int),
  ))
  case rows {
    [] ->
      Error(
        "Tapback skipped: message reference is unknown, already reacted to, or the chat is on cooldown",
      )
    _ -> Ok(Nil)
  }
}
