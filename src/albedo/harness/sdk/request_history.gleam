//// Request observations needed to bound a memory to the completed model call.

import albedo/daemon/requests
import albedo/daemon/store
import gleam/option.{type Option}
import gleam/result

pub type LastTurn {
  LastTurn(seq: Option(Int), head_hash: String, inputs: Int)
}

/// The latest successful turn attached to the transcript, with its exact input
/// identity. Background pings do not change which turn is returned.
pub fn last_turn(
  ledger: store.Store,
  session: String,
) -> Result(Option(LastTurn), String) {
  requests.last_turn(ledger, session)
  |> result.map(fn(found) {
    option.map(found, fn(pair) {
      let row = pair.0
      LastTurn(row.seq, row.head_hash, row.inputs)
    })
  })
}
