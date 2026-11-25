-- returns: VentRow
UPDATE paperclips SET status=@status,reply=@reply,resolution=@resolution,revision=revision+1,updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE id=@id AND revision=@revision RETURNING id,title,topic,message,suggestion,reply,status,session,cwd,created_at,resolution,resolved_by,revision,updated_at
