//// A moved session's artifacts, every version, and the files they name.

import albedo/transfer.{RowId, Shift, Table}

const scope = "session IN (SELECT id FROM transfer_scope)"

const artifacts =
  "artifact IN (SELECT id FROM artifacts WHERE session IN (SELECT id FROM transfer_scope))"

/// Content-addressed files named by any exported version's manifest.
const files =
  "hash IN (SELECT json_extract(file.value, '$.hash') FROM artifact_versions AS version, json_each(version.manifest) AS file WHERE version.artifact IN (SELECT id FROM artifacts WHERE session IN (SELECT id FROM transfer_scope)))"

/// Files are keyed by their hash, so one the target already has is kept.
pub fn adapter() -> transfer.Adapter {
  transfer.Adapter(
    ..transfer.declare(
      "artifacts",
      [
        Table("artifacts", 1, scope, ["sessions"]),
        Table("artifact_files", 1, files, ["artifact_versions"]),
        Table("artifact_versions", 1, artifacts, ["artifacts"]),
        Table("artifact_state", 1, artifacts, ["artifacts"]),
        Table("artifact_errors", 1, artifacts, ["artifact_versions"]),
      ],
      [],
    ),
    shifts: [Shift("artifact_errors", "id", RowId("artifact_errors"))],
    shared: ["artifact_files"],
    workspaces: [#("artifacts", "workspace")],
  )
}
