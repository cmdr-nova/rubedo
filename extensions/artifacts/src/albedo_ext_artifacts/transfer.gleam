//// A moved session's artifacts, every version, and the files they name.

import albedo_sdk/transfer.{RowId, Shift, Table}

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
        Table("artifacts", 1, scope),
        Table("artifact_files", 1, files),
        Table("artifact_versions", 1, artifacts),
        Table("artifact_state", 1, artifacts),
        Table("artifact_errors", 1, artifacts),
      ],
      [
        transfer.Excluded(
          "artifact_uploads",
          "when this daemon last saw each file uploaded; it only spares an in-flight save's files from this daemon's deletes",
        ),
      ],
    ),
    shifts: [Shift("artifact_errors", "id", RowId("artifact_errors"))],
    shared: ["artifact_files"],
    workspaces: [#("artifacts", "workspace")],
  )
}
