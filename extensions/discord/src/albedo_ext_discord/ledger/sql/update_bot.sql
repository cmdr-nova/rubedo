-- albedo: binds name:TEXT?, token:TEXT?, owner_id:TEXT?, enabled:INTEGER?, id:TEXT, revision:INTEGER
UPDATE discord_bots SET
  name=coalesce(@name,name),
  token=coalesce(@token,token),
  owner_id=coalesce(@owner_id,owner_id),
  enabled=coalesce(@enabled,enabled),
  revision=revision+1,
  application_id=CASE WHEN @token IS NULL THEN application_id END,
  user_id=CASE WHEN @token IS NULL THEN user_id END,
  username=CASE WHEN @token IS NULL THEN username END
WHERE id=@id AND revision=@revision
