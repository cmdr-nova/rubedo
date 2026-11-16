//// Request identities and the observation needed to bound a memory to the
//// completed model call. The daemon records provider request rows.

import albedo/harness/sdk/storage
import albedo/harness/sdk/store
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

/// What makes cache analysis possible without storing requests: the request
/// head (instructions and tools) as a hash, how many projected inputs the
/// request carries, and a projection identity that changes exactly when
/// compaction changes what precedes the verbatim tail: the count of original
/// inputs the projection replaced and a hash of the replacement part. Within
/// one projection the request is append-only, so these tell a warm prefix
/// from a rewrite.
pub type Prefix {
  Prefix(
    head_hash: String,
    inputs: Int,
    replaced: Option(Int),
    projection_hash: Option(String),
    strategy: Option(String),
  )
}

pub type LastTurn {
  LastTurn(seq: Option(Int), head_hash: String, inputs: Int)
}

/// The latest successful turn attached to the transcript, with its exact input
/// identity. Background pings do not change which turn is returned.
pub fn last_turn(
  ledger: storage.Storage,
  session: String,
) -> Result(Option(LastTurn), String) {
  use _ <- result.try(permitted(ledger, "last_turn", session))
  storage.snapshot(
    ledger,
    last_turn_in(_, session, "seq,head_hash,inputs", {
      use seq <- decode.field(0, decode.optional(decode.int))
      use head_hash <- decode.field(1, decode.string)
      use inputs <- decode.field(2, decode.int)
      decode.success(LastTurn(seq, head_hash, inputs))
    }),
  )
}

/// The output tokens the provider reported for each of `session`'s calls
/// `ids`, thinking included; a call that reported none is absent.
pub fn outputs(
  ledger: storage.Storage,
  session: String,
  ids: List(Int),
) -> Result(Dict(Int, Int), String) {
  use _ <- result.try(permitted(ledger, "outputs", session))
  storage.read(
    ledger,
    "SELECT id,output_tokens FROM provider_requests WHERE session=? AND output_tokens IS NOT NULL AND id IN (SELECT value FROM json_each(?))",
    [
      sqlight.text(session),
      sqlight.text(json.to_string(json.array(ids, json.int))),
    ],
    {
      use id <- decode.field(0, decode.int)
      use tokens <- decode.field(1, decode.int)
      decode.success(#(id, tokens))
    },
  )
  |> result.map(dict.from_list)
}

/// The session's latest completed turn call whose response the transcript
/// holds, read on the caller's connection as `columns` decoded by `row`.
/// The daemon reads its full request row through this same selection.
/// Only core calls this: it reads through a raw connection, which no
/// capability check covers, so the `albedo_extension_raw_store` lint
/// refuses it in extension code.
pub fn last_turn_in(
  db: sqlight.Connection,
  session: String,
  columns: String,
  row: decode.Decoder(a),
) -> Result(Option(a), String) {
  store.rows(
    db,
    "SELECT "
      <> columns
      <> " FROM provider_requests WHERE session=? AND kind='turn' AND outcome='ok' AND seq IS NOT NULL ORDER BY id DESC LIMIT 1",
    [sqlight.text(session)],
    row,
  )
  |> result.map(fn(rows) {
    case rows {
      [] -> None
      [turn, ..] -> Some(turn)
    }
  })
}

/// `storage.permit_session` for this module's `function`, which reads
/// `session`'s stored history (`capability.session_functions`).
fn permitted(
  ledger: storage.Storage,
  function: String,
  session: String,
) -> Result(Nil, String) {
  storage.permit_session(
    ledger,
    "albedo/harness/sdk/request_history",
    function,
    session,
  )
}
