//// The single send path shared by automatic answers, explicit replies, and
//// unsolicited outbound messages. `thread` only changes how a reply appears:
//// it never changes the reservation, which stays one reply per received
//// message.

import albedo_ext_photon/ledger
import albedo_sdk/helper_port
import albedo_sdk/storage
import gleam/dynamic/decode
import gleam/json
import gleam/option.{type Option}
import gleam/result

const text_timeout_ms = 20_000

/// Covers UploadAttachment (120 s) plus SendAttachmentMessage (30 s) with
/// margin so the helper reports its own failure before the port times out.
const attachment_timeout_ms = 160_000

pub fn reply(
  db: storage.Storage,
  pair: ledger.Pair,
  helper: helper_port.Helper,
  guid: String,
  text: String,
  thread: Bool,
) -> Result(String, String) {
  use reservation <- result.try(ledger.reserve_reply(
    db,
    pair,
    guid,
    ledger.TextContent(text),
  ))
  case reservation {
    ledger.AlreadySent(sent) -> Ok(sent)
    ledger.Send -> send_reserved(db, pair, helper, guid, text, thread)
  }
}

pub fn send(
  db: storage.Storage,
  pair: ledger.Pair,
  helper: helper_port.Helper,
  key: Option(String),
  text: String,
) -> Result(String, String) {
  use reservation <- result.try(ledger.reserve_send(
    db,
    pair,
    key,
    ledger.TextContent(text),
  ))
  case reservation {
    ledger.SendAlreadySent(sent) -> Ok(sent)
    ledger.SendMessage(send_key, client_id) ->
      send_reserved_message(db, pair, helper, send_key, client_id, text)
  }
}

pub fn send_attachment(
  db: storage.Storage,
  pair: ledger.Pair,
  helper: helper_port.Helper,
  key: Option(String),
  path: String,
  filename: String,
  audio: Bool,
  content: ledger.Content,
) -> Result(String, String) {
  use reservation <- result.try(ledger.reserve_send(db, pair, key, content))
  case reservation {
    ledger.SendAlreadySent(sent) -> Ok(sent)
    ledger.SendMessage(send_key, client_id) ->
      send_reserved_attachment(
        db,
        pair,
        helper,
        send_key,
        client_id,
        path,
        filename,
        audio,
      )
  }
}

pub fn reply_attachment(
  db: storage.Storage,
  pair: ledger.Pair,
  helper: helper_port.Helper,
  guid: String,
  path: String,
  filename: String,
  thread: Bool,
  audio: Bool,
  content: ledger.Content,
) -> Result(String, String) {
  use reservation <- result.try(ledger.reserve_reply(db, pair, guid, content))
  case reservation {
    ledger.AlreadySent(sent) -> Ok(sent)
    ledger.Send ->
      send_reserved_attachment_reply(
        db,
        pair,
        helper,
        guid,
        path,
        filename,
        thread,
        audio,
      )
  }
}

/// Sends once for a reply reservation the caller already owns.
pub fn send_reserved(
  db: storage.Storage,
  pair: ledger.Pair,
  helper: helper_port.Helper,
  guid: String,
  text: String,
  thread: Bool,
) -> Result(String, String) {
  use outcome <- result.try(send_frame(
    helper,
    [
      #("op", json.string("reply")),
      #("guid", json.string(guid)),
      #("text", json.string(text)),
      #("thread", json.bool(thread)),
      #("idempotencyKey", json.string("albedo-photon-" <> guid)),
    ],
    "reply",
    text_timeout_ms,
  ))
  settle_reply(db, pair, guid, "reply", outcome)
}

fn send_reserved_message(
  db: storage.Storage,
  pair: ledger.Pair,
  helper: helper_port.Helper,
  send_key: String,
  client_id: String,
  text: String,
) -> Result(String, String) {
  use outcome <- result.try(send_frame(
    helper,
    [
      #("op", json.string("send")),
      #("text", json.string(text)),
      #("idempotencyKey", json.string(client_id)),
    ],
    "message",
    text_timeout_ms,
  ))
  settle_send(db, pair, send_key, "message", outcome)
}

fn send_reserved_attachment(
  db: storage.Storage,
  pair: ledger.Pair,
  helper: helper_port.Helper,
  send_key: String,
  client_id: String,
  path: String,
  filename: String,
  audio: Bool,
) -> Result(String, String) {
  use outcome <- result.try(send_frame(
    helper,
    [
      #("op", json.string("send_attachment")),
      #("path", json.string(path)),
      #("filename", json.string(filename)),
      #("isAudioMessage", json.bool(audio)),
      #("idempotencyKey", json.string(client_id)),
    ],
    "attachment",
    attachment_timeout_ms,
  ))
  settle_send(db, pair, send_key, "attachment", outcome)
}

fn send_reserved_attachment_reply(
  db: storage.Storage,
  pair: ledger.Pair,
  helper: helper_port.Helper,
  guid: String,
  path: String,
  filename: String,
  thread: Bool,
  audio: Bool,
) -> Result(String, String) {
  use outcome <- result.try(send_frame(
    helper,
    [
      #("op", json.string("reply_attachment")),
      #("guid", json.string(guid)),
      #("path", json.string(path)),
      #("filename", json.string(filename)),
      #("thread", json.bool(thread)),
      #("isAudioMessage", json.bool(audio)),
      #("idempotencyKey", json.string("albedo-photon-" <> guid)),
    ],
    "attachment reply",
    attachment_timeout_ms,
  ))
  settle_reply(db, pair, guid, "attachment reply", outcome)
}

fn settle_reply(
  db: storage.Storage,
  pair: ledger.Pair,
  guid: String,
  label: String,
  outcome: SendOutcome,
) -> Result(String, String) {
  case outcome {
    Sent("") -> Error(label <> " delivery is uncertain: invalid receipt")
    Sent(sent) -> ledger.record_sent(db, pair, guid, sent)
    Refused(code) -> {
      use _ <- result.try(ledger.release_refused(db, pair, guid))
      Error("Photon refused the " <> label <> ": " <> code)
    }
    UploadFailed(reason) -> {
      use _ <- result.try(ledger.release_refused(db, pair, guid))
      Error("Photon attachment upload failed: " <> reason)
    }
  }
}

fn settle_send(
  db: storage.Storage,
  pair: ledger.Pair,
  send_key: String,
  label: String,
  outcome: SendOutcome,
) -> Result(String, String) {
  case outcome {
    Sent("") -> Error(label <> " delivery is uncertain: invalid receipt")
    Sent(sent) -> ledger.record_send_sent(db, pair, send_key, sent)
    Refused(code) -> {
      use _ <- result.try(ledger.release_refused_send(db, pair, send_key))
      Error("Photon refused the " <> label <> ": " <> code)
    }
    UploadFailed(reason) -> {
      use _ <- result.try(ledger.release_refused_send(db, pair, send_key))
      Error("Photon attachment upload failed: " <> reason)
    }
  }
}

type SendOutcome {
  Sent(String)
  Refused(String)
  UploadFailed(String)
}

fn send_frame(
  helper: helper_port.Helper,
  fields: List(#(String, json.Json)),
  label: String,
  timeout_ms: Int,
) -> Result(SendOutcome, String) {
  use sent <- result.try(
    helper_port.call(helper, fields, timeout_ms)
    |> result.map_error(fn(reason) {
      label <> " delivery is uncertain; check Messages: " <> reason
    }),
  )
  decode.run(
    sent,
    decode.one_of(decode.map(decode.string, Sent), [
      decode.map(decode.at(["refused"], decode.string), Refused),
      decode.map(decode.at(["upload_failed"], decode.string), UploadFailed),
    ]),
  )
  |> result.replace_error(label <> " delivery is uncertain: invalid receipt")
}
