-- returns: ItemRow
UPDATE work SET title=@title,notes=@notes,status=@status,session=@session,run=@run,revision=revision+1,updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE cwd=@workspace AND id=@id AND revision=@revision RETURNING id,title,notes,status,parent,session,run,revision,cwd,created_at,updated_at
