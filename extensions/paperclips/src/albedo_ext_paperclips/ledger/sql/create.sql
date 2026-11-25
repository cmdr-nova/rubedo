-- returns: VentRow
INSERT INTO paperclips(cwd,title,topic,message,suggestion,session) VALUES(@cwd,@title,@topic,@message,@suggestion,@session) RETURNING id,title,topic,message,suggestion,reply,status,session,cwd,created_at,resolution,resolved_by,revision,updated_at
