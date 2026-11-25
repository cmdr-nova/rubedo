-- returns: VersionRow
SELECT v.version,v.entry,v.manifest,v.cell,v.created_at,v.bytes FROM artifact_versions v WHERE v.artifact=@id ORDER BY v.version DESC
