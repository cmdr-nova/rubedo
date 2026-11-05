//// The daemon's own durable session state, declared for session transfer.
////
//// Every table the daemon core creates appears here once, as a row set a
//// transfer carries or as an exclusion with its reason. Extensions declare
//// their own tables through `extension.TransferPlugin`.

import albedo/transfer
import gleam/list
import gleam/result

pub fn adapter() -> transfer.Adapter {
  transfer.Adapter(
    "core",
    [
      transfer.Table("sessions", 1, "id IN (SELECT id FROM transfer_scope)", []),
      transfer.Table(
        "transcript",
        1,
        "session IN (SELECT id FROM transfer_scope)",
        ["sessions"],
      ),
      transfer.Table(
        "transcript_calls",
        1,
        "session IN (SELECT id FROM transfer_scope)",
        ["transcript"],
      ),
      transfer.Table(
        "transcript_traces",
        1,
        "session IN (SELECT id FROM transfer_scope)",
        ["sessions"],
      ),
      transfer.Table(
        "transcript_quarantine",
        1,
        "session IN (SELECT id FROM transfer_scope)",
        ["sessions"],
      ),
      transfer.Table(
        "session_profile_renames",
        1,
        "session IN (SELECT id FROM transfer_scope)",
        ["sessions"],
      ),
      transfer.Table(
        "session_prompts",
        1,
        "session IN (SELECT id FROM transfer_scope)",
        ["sessions"],
      ),
      transfer.Table(
        "session_profiles",
        1,
        "session IN (SELECT id FROM transfer_scope)",
        ["sessions"],
      ),
      transfer.Table(
        "session_creation",
        1,
        "session_id IN (SELECT id FROM transfer_scope)",
        ["sessions"],
      ),
      transfer.Table(
        "session_selection",
        1,
        "session IN (SELECT id FROM transfer_scope)",
        ["sessions"],
      ),
      transfer.Table(
        "session_visits",
        1,
        "session_id IN (SELECT id FROM transfer_scope)",
        ["sessions"],
      ),
      transfer.Table(
        "session_extensions",
        1,
        "session IN (SELECT id FROM transfer_scope)",
        ["sessions"],
      ),
      transfer.Table(
        "operations",
        1,
        "target IN (SELECT id FROM transfer_scope)",
        ["sessions"],
      ),
      transfer.Table(
        "pending_inputs",
        1,
        "session IN (SELECT id FROM transfer_scope)",
        ["operations"],
      ),
      transfer.Table(
        "submission_events",
        1,
        "session IN (SELECT id FROM transfer_scope)",
        ["sessions"],
      ),
      transfer.Table(
        "continuation_markers",
        1,
        "session IN (SELECT id FROM transfer_scope)",
        ["sessions"],
      ),
      transfer.Table(
        "input_turns",
        1,
        "session IN (SELECT id FROM transfer_scope)",
        ["sessions"],
      ),
      transfer.Table(
        "provider_requests",
        1,
        "session IN (SELECT id FROM transfer_scope)",
        ["sessions"],
      ),
      transfer.Table(
        "shell_commands",
        1,
        "session IN (SELECT id FROM transfer_scope)",
        ["sessions"],
      ),
      transfer.Table(
        "shell_command_output",
        1,
        "session IN (SELECT id FROM transfer_scope)",
        ["shell_commands"],
      ),
      transfer.Table(
        "session_family",
        1,
        "session IN (SELECT id FROM transfer_scope)",
        ["sessions"],
      ),
      transfer.Table(
        "mail",
        1,
        "recipient IN (SELECT id FROM transfer_scope) OR sender IN (SELECT id FROM transfer_scope)",
        ["sessions"],
      ),
      transfer.Table(
        "images",
        1,
        "EXISTS (SELECT 1 FROM transcript t WHERE t.session IN (SELECT id FROM transfer_scope) AND instr(t.payload,CAST('stored_data' AS BLOB))>0 AND instr(t.payload,CAST(images.hash AS BLOB))>0) OR EXISTS (SELECT 1 FROM session_prompts p WHERE p.session IN (SELECT id FROM transfer_scope) AND p.kind='pinned' AND instr(p.context,CAST(images.hash AS BLOB))>0)",
        [],
      ),
    ],
    [
      transfer.Excluded(
        "migrations",
        "daemon-wide markers of upgrades this home applied",
      ),
      transfer.Excluded(
        "quota_sample",
        "account quota readings belong to the daemon, not a session",
      ),
      transfer.Excluded(
        "session_preferences_import",
        "a one-time marker of this home's preference import",
      ),
      transfer.Excluded("transfers", "this daemon's own transfer receipts"),
    ],
    files,
  )
}

/// Each session's shell captures and its saved kernel state, when it has one.
/// The namespace is best effort: a target that cannot restore it starts fresh.
fn files(scope: transfer.Scope) -> Result(List(transfer.File), String) {
  list.try_map(scope.sessions, fn(session) {
    let captures = scope.home <> "/shell-output/" <> session
    use names <- result.try(regular_files(captures))
    let state = scope.home <> "/kernels/" <> session <> ".state"
    let kernel = case is_regular(state) {
      True -> [transfer.OnDisk("kernels/" <> session <> ".state", state)]
      False -> []
    }
    Ok(list.append(
      list.map(names, fn(name) {
        transfer.OnDisk(
          "shell-output/" <> session <> "/" <> name,
          captures <> "/" <> name,
        )
      }),
      kernel,
    ))
  })
  |> result.map(list.flatten)
}

/// The names of the regular files directly in `directory`; none when it is missing.
@external(erlang, "albedo_transfers", "regular_files")
fn regular_files(directory: String) -> Result(List(String), String)

@external(erlang, "albedo_transfers", "is_regular")
fn is_regular(path: String) -> Bool
