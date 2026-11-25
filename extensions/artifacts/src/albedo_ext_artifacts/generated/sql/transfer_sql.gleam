/// Generated from src/albedo_ext_artifacts/transfer/sql/artifact_scope.sql
pub const artifact_scope =
  "artifact IN (SELECT id FROM artifacts WHERE session IN (SELECT id FROM transfer_scope))"

/// Generated from src/albedo_ext_artifacts/transfer/sql/file_scope.sql
pub const file_scope =
  "hash IN (SELECT json_extract(file.value, '$.hash') FROM artifact_versions AS version, json_each(version.manifest) AS file WHERE version.artifact IN (SELECT id FROM artifacts WHERE session IN (SELECT id FROM transfer_scope)))"
