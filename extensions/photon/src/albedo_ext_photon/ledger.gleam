//// The checkpoint and the corresponding session input commit together.

import albedo_sdk/input
import albedo_sdk/letter
import albedo_sdk/session_info
import albedo_sdk/sessions
import albedo_sdk/storage
import gleam/bit_array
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
  Text(guid: String, text: String)
}

pub const tables = ["photon_checkpoints", "photon_messages", "photon_replies"]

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
      let key =
        json.to_string(json.array(
          ["photon", pair.session, pair.server, pair.recipient, text.guid],
          json.string,
        ))
      let body = bounded_body("iMessage [" <> text.guid <> "]: " <> text.text)
      use _ <- result.try(
        inbox.post_in(
          conn,
          input.Input(
            pair.session,
            input.Outside("photon"),
            letter.Event,
            body,
            body,
            letter.AfterTurn,
            input.Once(key),
          ),
        )
        |> result.map_error(input.refused_text),
      )
      storage.run(
        conn,
        "INSERT INTO photon_messages (session,server,recipient,guid) VALUES(?,?,?,?) ON CONFLICT DO NOTHING",
        list.append(keys(pair), [sqlight.text(text.guid)]),
      )
    }
  })
  storage.run(
    conn,
    "INSERT INTO photon_checkpoints (session,server,recipient,sequence) VALUES(?,?,?,?) ON CONFLICT (session,server,recipient) DO UPDATE SET sequence=max(sequence,excluded.sequence)",
    list.append(keys(pair), [sqlight.int(sequence)]),
  )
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
  use reserved <- result.try(storage.rows(
    conn,
    "
    INSERT INTO photon_replies(session,server,recipient,guid,text)
    SELECT session,server,recipient,guid,?5 FROM photon_messages
     WHERE session=?1 AND server=?2 AND recipient=?3 AND guid=?4
    ON CONFLICT DO NOTHING RETURNING 1",
    list.append(key, [sqlight.text(text)]),
    decode.at([0], decode.int),
  ))
  case reserved {
    [_] -> Ok(Send)
    _ ->
      previous_reply(
        conn,
        key,
        text,
        "unknown message reference for this pairing",
      )
      |> result.map(AlreadySent)
  }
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
