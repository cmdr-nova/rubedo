//// A moved session's artifacts, every version, and the files they name.

import albedo_ext_artifacts/generated/sql/transfer_sql
import albedo_sdk/transfer.{RowId, Shift, Table}

/// Files are keyed by their hash, so one the target already has is kept.
pub fn adapter() -> transfer.Adapter {
  transfer.Adapter(
    ..transfer.declare(
      "artifacts",
      [
        Table("artifacts", 1, transfer.session_scope),
        Table("artifact_files", 1, transfer_sql.file_scope),
        Table("artifact_versions", 1, transfer_sql.artifact_scope),
        Table("artifact_state", 1, transfer_sql.artifact_scope),
        Table("artifact_errors", 1, transfer_sql.artifact_scope),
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
