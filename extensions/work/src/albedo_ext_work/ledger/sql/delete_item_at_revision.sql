-- returns: ItemRow
DELETE FROM work WHERE cwd=@workspace AND id=@id AND revision=@revision RETURNING id,title,notes,status,parent,session,run,revision,cwd,created_at,updated_at
