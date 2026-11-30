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

pub fn reply(
  db: storage.Storage,
  pair: ledger.Pair,
  helper: helper_port.Helper,
  guid: String,
  text: String,
  thread: Bool,
) -> Result(String, String) {
  use reservation <- result.try(ledger.reserve_reply(db, pair, guid, text))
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
  use reservation <- result.try(ledger.reserve_send(db, pair, key, text))
  case reservation {
    ledger.SendAlreadySent(sent) -> Ok(sent)
    ledger.SendMessage(send_key, client_id) ->
      send_reserved_message(db, pair, helper, send_key, client_id, text)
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
  ))
  case outcome {
    Sent("") -> Error("reply delivery is uncertain: invalid receipt")
    Sent(sent) -> ledger.record_sent(db, pair, guid, sent)
    Refused(code) -> {
      use _ <- result.try(ledger.release_refused(db, pair, guid))
      Error("Photon refused the reply: " <> code)
    }
  }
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
  ))
  case outcome {
    Sent("") -> Error("message delivery is uncertain: invalid receipt")
    Sent(sent) -> ledger.record_send_sent(db, pair, send_key, sent)
    Refused(code) -> {
      use _ <- result.try(ledger.release_refused_send(db, pair, send_key))
      Error("Photon refused the message: " <> code)
    }
  }
}

type SendOutcome {
  Sent(String)
  Refused(String)
}

fn send_frame(
  helper: helper_port.Helper,
  fields: List(#(String, json.Json)),
  label: String,
) -> Result(SendOutcome, String) {
  use sent <- result.try(
    helper_port.call(helper, fields, 20_000)
    |> result.map_error(fn(reason) {
      label <> " delivery is uncertain; check Messages: " <> reason
    }),
  )
  decode.run(
    sent,
    decode.one_of(decode.map(decode.string, Sent), [
      decode.map(decode.at(["refused"], decode.string), Refused),
    ]),
  )
  |> result.replace_error(label <> " delivery is uncertain: invalid receipt")
}
