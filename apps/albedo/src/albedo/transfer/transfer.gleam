//// The daemon's own durable session state, declared for session transfer.
////
//// Every table the daemon core creates appears here once, as a row set a
//// transfer carries or as an exclusion with its reason, except the kernel's,
//// which `kernel/transfer` declares. Extensions declare their own tables
//// through `extension.TransferPlugin`.

import albedo/kernel/state_file
import albedo/kernel/transfer as kernel_transfer
import albedo/runtime
import albedo/transfer/transfer_files
import albedo_sdk/extension
import albedo_sdk/transfer.{RowId, Shift, Transcript}
import gleam/bool
import gleam/list
import gleam/result
import gleam/string

/// The core's declarations, the kernel's, then each installed extension's.
pub fn adapters(host: runtime.Runtime) -> List(transfer.Adapter) {
  [
    adapter(),
    kernel_transfer.adapter(),
    ..extension.transfers(runtime.installed(host))
  ]
}

pub fn adapter() -> transfer.Adapter {
  transfer.Adapter(
    ..transfer.declare(
      "core",
      [
        transfer.Table("sessions", 1, "id IN (SELECT id FROM transfer_scope)"),
        // Before `transcript`, whose insert trigger adds the rows it already has.
        transfer.Table(
          "session_profiles",
          1,
          "session IN (SELECT id FROM transfer_scope)",
        ),
        transfer.Table(
          "transcript",
          1,
          "session IN (SELECT id FROM transfer_scope)",
        ),
        transfer.Table(
          "transcript_calls",
          1,
          "session IN (SELECT id FROM transfer_scope)",
        ),
        transfer.Table(
          "transcript_traces",
          1,
          "session IN (SELECT id FROM transfer_scope)",
        ),
        transfer.Table(
          "transcript_quarantine",
          1,
          "session IN (SELECT id FROM transfer_scope)",
        ),
        transfer.Table(
          "session_profile_renames",
          1,
          "session IN (SELECT id FROM transfer_scope)",
        ),
        transfer.Table(
          "session_prompts",
          1,
          "session IN (SELECT id FROM transfer_scope)",
        ),
        transfer.Table(
          "session_side_questions",
          1,
          "session IN (SELECT id FROM transfer_scope)",
        ),
        transfer.Table(
          "session_creation",
          1,
          "session_id IN (SELECT id FROM transfer_scope)",
        ),
        transfer.Table(
          "session_selection",
          1,
          "session IN (SELECT id FROM transfer_scope)",
        ),
        transfer.Table(
          "session_visits",
          1,
          "session_id IN (SELECT id FROM transfer_scope)",
        ),
        transfer.Table(
          "session_extensions",
          1,
          "session IN (SELECT id FROM transfer_scope)",
        ),
        transfer.Table(
          "operations",
          1,
          "target IN (SELECT id FROM transfer_scope)",
        ),
        transfer.Table(
          "pending_inputs",
          1,
          "session IN (SELECT id FROM transfer_scope)",
        ),
        transfer.Table(
          "submission_events",
          1,
          "session IN (SELECT id FROM transfer_scope)",
        ),
        transfer.Table(
          "continuation_markers",
          1,
          "session IN (SELECT id FROM transfer_scope)",
        ),
        transfer.Table(
          "input_turns",
          1,
          "session IN (SELECT id FROM transfer_scope)",
        ),
        transfer.Table(
          "provider_requests",
          1,
          "session IN (SELECT id FROM transfer_scope)",
        ),
        transfer.Table(
          "shell_commands",
          1,
          "session IN (SELECT id FROM transfer_scope)",
        ),
        transfer.Table(
          "shell_command_output",
          1,
          "session IN (SELECT id FROM transfer_scope)",
        ),
        // A root that is another session's child moves as a root: its parent
        // stays behind.
        transfer.Table(
          "session_family",
          1,
          "session IN (SELECT id FROM transfer_scope) AND parent IN (SELECT id FROM transfer_scope)",
        ),
        // Letters the sessions received; a sender left behind becomes NULL on
        // import, as `mail.sender` does when its session is deleted.
        transfer.Table(
          "mail",
          1,
          "recipient IN (SELECT id FROM transfer_scope)",
        ),
        transfer.Table(
          "images",
          1,
          "EXISTS (SELECT 1 FROM transcript t WHERE t.session IN (SELECT id FROM transfer_scope) AND instr(t.payload,CAST('stored_data' AS BLOB))>0 AND instr(t.payload,CAST(images.hash AS BLOB))>0) OR EXISTS (SELECT 1 FROM session_prompts p WHERE p.session IN (SELECT id FROM transfer_scope) AND p.kind='pinned' AND instr(p.context,CAST(images.hash AS BLOB))>0) OR hash IN (SELECT hash FROM transfer_images)",
        ),
      ],
      [
        transfer.Excluded(
          "migrations",
          "daemon-wide markers of upgrades this home applied",
        ),
        transfer.Excluded(
          "image_thumbnails",
          "derived thumbnail variants rebuilt on demand from images",
        ),
        transfer.Excluded(
          "image_copies",
          "derived copies of clips sent to models, made again on demand",
        ),
        transfer.Excluded(
          "breaking_migrations",
          "upgrades this home ran that older daemons cannot read; the target records its own",
        ),
        transfer.Excluded(
          "quota_sample",
          "account quota readings belong to the daemon, not a session",
        ),
        transfer.Excluded(
          "usage_hours",
          "usage belongs to the daemon that made the calls",
        ),
        transfer.Excluded(
          "transcript_links",
          "the transcript row from which this daemon records first_sent_by; the target keeps its own",
        ),
        transfer.Excluded(
          "transcript_text_pending",
          "rows waiting for this home's text index; the target's triggers queue the rows it receives",
        ),
        transfer.Excluded(
          "session_preferences_import",
          "a one-time marker of this home's preference import",
        ),
        transfer.Excluded("transfers", "this daemon's own transfer receipts"),
        transfer.Excluded(
          "mail_outbox",
          "letters waiting for or sent to another daemon; a later move starts fresh",
        ),
        transfer.Excluded(
          "mail_peers",
          "this daemon's reachability of the daemons it forwards letters to",
        ),
        transfer.Excluded(
          "mail_stops",
          "why a stopped child stopped; its letter says so in words, so a moved letter reads as a plain unreviewed answer",
        ),
        transfer.Excluded(
          "mail_remote",
          "where a sender on another daemon lives, for letters admitted here",
        ),
        transfer.Excluded(
          "family_remote",
          "relatives on another daemon, recorded here when a move arrived",
        ),
        transfer.Excluded(
          "moves",
          "a move's driver ledger stays with the daemon that drove it",
        ),
        transfer.Excluded(
          "move_occurrences",
          "what a moving session ran here, reported to the target at finish",
        ),
        transfer.Excluded(
          "transfer_occurrences",
          "what another daemon delivered before a move, for this daemon to skip",
        ),
      ],
    ),
    files:,
    shifts: shifts(),
    shared: ["images"],
    workspaces: [#("sessions", "cwd"), #("sessions", "desired_workspace")],
    install:,
  )
}

/// Every core column holding a transcript position or a row id of its own.
/// `sessions.input_order` and `operations.acceptance_order` count per
/// session; `prepared_head`, `session_prompts.head` and
/// `provider_requests.replaced` count inputs, not positions.
fn shifts() -> List(transfer.Shift) {
  [
    Shift("transcript", "seq", Transcript),
    Shift("transcript", "produced_by", RowId("provider_requests")),
    Shift("transcript", "first_sent_by", RowId("provider_requests")),
    Shift("transcript_calls", "seq", Transcript),
    Shift("transcript_quarantine", "seq", Transcript),
    Shift("submission_events", "seq", Transcript),
    Shift("continuation_markers", "seq", Transcript),
    Shift("session_side_questions", "checkpoint", Transcript),
    Shift("operations", "committed_seq", Transcript),
    Shift("pending_inputs", "seq", RowId("pending_inputs")),
    Shift("shell_commands", "history_seq", Transcript),
    Shift("session_profile_renames", "through_seq", Transcript),
    Shift("provider_requests", "id", RowId("provider_requests")),
    Shift("provider_requests", "seq", Transcript),
  ]
}

/// Each session's shell captures and its saved kernel state, when it has one.
/// The namespace is best effort: a target that cannot restore it starts fresh.
fn files(scope: transfer.Scope) -> Result(List(transfer.File), String) {
  list.try_map(scope.sessions, fn(session) {
    let state = "kernels/" <> session <> ".state"
    use captures <- result.try(directory_files(
      scope.home,
      "shell-output/" <> session,
      "",
    ))
    use originals <- result.try(directory_files(
      scope.home,
      state_file.originals(state),
      ".state",
    ))
    let kernel = case transfer_files.is_regular(scope.home <> "/" <> state) {
      True -> [transfer.OnDisk(state, scope.home <> "/" <> state)]
      False -> []
    }
    Ok(list.flatten([captures, kernel, originals]))
  })
  |> result.map(list.flatten)
}

fn directory_files(
  home: String,
  folder: String,
  suffix: String,
) -> Result(List(transfer.File), String) {
  use names <- result.map(transfer_files.regular_files(home <> "/" <> folder))
  names
  |> list.filter(string.ends_with(_, suffix))
  |> list.map(fn(name) {
    let path = folder <> "/" <> name
    transfer.OnDisk(path, home <> "/" <> path)
  })
}

/// Places shell captures and saved kernel state where the target's daemon
/// keeps them; a file already there is kept, so a resumed install repeats
/// nothing. A kernel state that cannot be placed is reported, not fatal.
fn install(
  scope: transfer.Scope,
  _origin: transfer.Origin,
  staged: List(transfer.Staged),
) -> Result(List(String), String) {
  list.try_fold(staged, [], fn(lost, file) {
    use <- bool.guard(
      string.contains(file.name, ".."),
      Error("staged file " <> file.name <> " leaves the daemon home"),
    )
    let target = scope.home <> "/" <> file.name
    case string.starts_with(file.name, "kernels/") {
      True ->
        case transfer_files.install_file(file.path, target) {
          Ok(_) -> Ok(lost)
          Error(_) -> Ok(list.append(lost, ["python namespace"]))
        }
      False ->
        transfer_files.install_file(file.path, target)
        |> result.replace(lost)
    }
  })
}
