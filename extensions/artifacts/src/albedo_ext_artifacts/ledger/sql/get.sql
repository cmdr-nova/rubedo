-- returns: ArtifactRow
SELECT a.id AS id!,a.key,a.title,a.version,CAST((SELECT count(*) FROM artifact_versions c WHERE c.artifact=a.id) AS INTEGER) AS versions!,v.entry,a.session,a.workspace,a.created_at,a.updated_at,v.bytes FROM artifacts a JOIN artifact_versions v ON v.artifact=a.id AND v.version=a.version WHERE a.id=@id
