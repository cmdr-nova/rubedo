DELETE FROM artifact_files WHERE hash NOT IN (SELECT json_extract(m.value,'$.hash') FROM artifact_versions v, json_each(v.manifest) m) AND hash NOT IN (SELECT hash FROM artifact_uploads)
