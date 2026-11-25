-- returns: ItemRow
SELECT id,title,notes,status,parent,session,run,revision,cwd,created_at,updated_at FROM work WHERE cwd IN (SELECT value FROM json_each(@workspaces)) AND id > @after ORDER BY id LIMIT @limit
