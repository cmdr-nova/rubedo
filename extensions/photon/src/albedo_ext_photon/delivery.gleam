//// The single send path shared by automatic answers and explicit replies.

import albedo_ext_photon/ledger
import albedo_sdk/helper_port
import albedo_sdk/storage
import gleam/dynamic/decode
import gleam/json
import gleam/result

pub fn reply(
  db: storage.Storage,
  pair: ledger.Pair,
  helper: helper_port.Helper,
  guid: String,
  text: String,
) -> Result(String, String) {
  use reservation <- result.try(ledger.reserve_reply(db, pair, guid, text))
  case reservation {
    ledger.AlreadySent(sent) -> Ok(sent)
    ledger.Send -> send_reserved(db, pair, helper, guid, text)
  }
}

/// Sends once for a reservation the caller already owns.
pub fn send_reserved(
  db: storage.Storage,
  pair: ledger.Pair,
  helper: helper_port.Helper,
  guid: String,
  text: String,
) -> Result(String, String) {
  use outcome <- result.try(send(helper, guid, text))
  case outcome {
    Sent("") -> Error("reply delivery is uncertain: invalid receipt")
    Sent(sent) -> ledger.record_sent(db, pair, guid, sent)
    Refused(code) -> {
      use _ <- result.try(ledger.release_refused(db, pair, guid))
      Error("Photon refused the reply: " <> code)
    }
  }
}

type SendOutcome {
  Sent(String)
  Refused(String)
}

fn send(
  helper: helper_port.Helper,
  guid: String,
  text: String,
) -> Result(SendOutcome, String) {
  use sent <- result.try(
    helper_port.call(
      helper,
      [
        #("op", json.string("reply")),
        #("guid", json.string(guid)),
        #("text", json.string(text)),
        #("idempotencyKey", json.string("albedo-photon-" <> guid)),
      ],
      20_000,
    )
    |> result.map_error(fn(reason) {
      "reply delivery is uncertain; check Messages: " <> reason
    }),
  )
  decode.run(
    sent,
    decode.one_of(decode.map(decode.string, Sent), [
      decode.map(decode.at(["refused"], decode.string), Refused),
    ]),
  )
  |> result.replace_error("reply delivery is uncertain: invalid receipt")
}
