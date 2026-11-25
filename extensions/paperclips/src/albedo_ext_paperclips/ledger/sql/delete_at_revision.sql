-- returns: VentRow
DELETE FROM paperclips WHERE id=@id AND revision=@revision RETURNING id,title,topic,message,suggestion,reply,status,session,cwd,created_at,resolution,resolved_by,revision,updated_at
