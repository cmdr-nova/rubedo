//// Request identities and the observation needed to bound a memory to the
//// completed model call. The daemon records provider request rows and runs
//// every statement on them (`core_tables.Requests`); these reads check the
//// caller's session rule first.

import albedo/harness/sdk/core_tables
import albedo/harness/sdk/storage
import gleam/dict.{type Dict}
import gleam/option.{type Option}
import gleam/result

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

pub type LastTurn =
  core_tables.LastTurn

fn rows(ledger: storage.Storage) -> core_tables.Requests {
  storage.core(ledger).requests
}

/// The latest successful turn attached to the transcript, with its exact input
/// identity. Background pings do not change which turn is returned.
pub fn last_turn(
  ledger: storage.Storage,
  session: String,
) -> Result(Option(LastTurn), String) {
  use _ <- result.try(permitted(ledger, "last_turn", session))
  storage.snapshot(ledger, rows(ledger).last_turn(_, session))
}

/// The output tokens the provider reported for each of `session`'s calls
/// `ids`, thinking included; a call that reported none is absent.
pub fn outputs(
  ledger: storage.Storage,
  session: String,
  ids: List(Int),
) -> Result(Dict(Int, Int), String) {
  use _ <- result.try(permitted(ledger, "outputs", session))
  storage.reading(ledger, rows(ledger).outputs(_, session, ids))
  |> result.map(dict.from_list)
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
