-- returns: VentRow
UPDATE paperclips SET status='resolved',resolution=@resolution,resolved_by=@session,revision=revision+1,updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE id=@id AND status IN ('open','acknowledged') RETURNING id,title,topic,message,suggestion,reply,status,session,cwd,created_at,resolution,resolved_by,revision,updated_at
