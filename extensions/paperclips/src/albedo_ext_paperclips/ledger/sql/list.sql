-- returns: VentRow
SELECT id,title,topic,message,suggestion,reply,status,session,cwd,created_at,resolution,resolved_by,revision,updated_at FROM paperclips ORDER BY id DESC LIMIT @limit
