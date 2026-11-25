-- returns: ItemRow
SELECT id,title,notes,status,parent,session,run,revision,cwd,created_at,updated_at FROM work WHERE cwd = @workspace AND id > @after ORDER BY id LIMIT @limit
