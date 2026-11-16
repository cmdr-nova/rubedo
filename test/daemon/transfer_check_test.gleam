//// What a target's transfer check refuses, and with which code. A source
//// reads `transfer_unsupported` from the check as an older target, so an
//// extension that is built in but failed to load must answer
//// `transfer_extension_unavailable` instead. E2E daemons can't quarantine an
//// extension on demand, so this calls the classifier with real adapters.

import albedo/daemon/transfers.{Refusal}
import albedo/transfer
import gleeunit/should

fn adapters() -> List(transfer.Adapter) {
  [
    transfer.declare("core", [transfer.Table("sessions", 1, "1")], []),
  ]
}

fn columns(table: String) -> Result(List(String), transfers.Refusal) {
  case table {
    "sessions" -> Ok(["id", "model"])
    _ -> Ok([])
  }
}

fn segment(
  owner: String,
  name: String,
  version: Int,
  columns: List(String),
) -> transfer.Segment {
  transfer.Segment(owner, name, version, columns, 0, 0, "")
}

fn code(segments: List(transfer.Segment), quarantined: List(String)) -> String {
  case transfers.admits(adapters(), quarantined, columns, segments) {
    Ok(Nil) -> "ok"
    Error(Refusal(code, _)) -> code
  }
}

pub fn a_target_with_every_column_admits_the_rows_test() -> Nil {
  code([segment("core", "sessions", 1, ["id"])], [])
  |> should.equal("ok")
}

pub fn a_column_or_version_the_target_lacks_is_a_version_refusal_test() -> Nil {
  code([segment("core", "sessions", 1, ["id", "pending_switch_model"])], [])
  |> should.equal("transfer_version")
  code([segment("core", "sessions", 2, ["id"])], [])
  |> should.equal("transfer_version")
}

pub fn an_extension_never_built_in_is_unsupported_test() -> Nil {
  code([segment("discord", "discord_bots", 1, ["id"])], [])
  |> should.equal("transfer_unsupported")
  code([segment("core", "session_profiles", 1, ["id"])], [])
  |> should.equal("transfer_unsupported")
}

pub fn an_extension_that_failed_to_load_is_unavailable_not_older_test() -> Nil {
  code([segment("discord", "discord_bots", 1, ["id"])], ["discord"])
  |> should.equal("transfer_extension_unavailable")
}
