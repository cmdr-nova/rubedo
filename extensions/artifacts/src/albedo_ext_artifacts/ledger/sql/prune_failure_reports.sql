DELETE FROM artifact_errors WHERE artifact=@id AND id NOT IN (SELECT id FROM artifact_errors WHERE artifact=@id ORDER BY id DESC LIMIT @kept_failures)
