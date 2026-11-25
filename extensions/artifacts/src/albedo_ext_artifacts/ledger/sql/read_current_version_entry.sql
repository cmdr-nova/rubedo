SELECT a.version,v.entry FROM artifacts a JOIN artifact_versions v ON v.artifact=a.id AND v.version=a.version WHERE a.id=@id
