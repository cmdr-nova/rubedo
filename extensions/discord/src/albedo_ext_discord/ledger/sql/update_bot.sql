-- albedo: binds name:TEXT?, token:TEXT?, token_ref:TEXT?, owner_id:TEXT?, enabled:INTEGER?, id:TEXT, revision:INTEGER
UPDATE discord_bots SET
  name=coalesce(@name,name),
  token=coalesce(@token,token),
  token_ref=coalesce(@token_ref,token_ref),
  owner_id=coalesce(@owner_id,owner_id),
  enabled=coalesce(@enabled,enabled),
  revision=revision+1,
  application_id=CASE WHEN @token IS NULL THEN application_id END,
  user_id=CASE WHEN @token IS NULL THEN user_id END,
  username=CASE WHEN @token IS NULL THEN username END
WHERE id=@id AND revision=@revision
RETURNING id
