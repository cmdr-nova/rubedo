-- albedo: fragment
hash IN (SELECT json_extract(file.value, '$.hash') FROM artifact_versions AS version, json_each(version.manifest) AS file WHERE version.artifact IN (SELECT id FROM artifacts WHERE session IN (SELECT id FROM transfer_scope)))
