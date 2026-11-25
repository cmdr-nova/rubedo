-- returns: ItemRow
SELECT id,title,notes,status,parent,session,run,revision,cwd,created_at,updated_at FROM work WHERE cwd IN (SELECT value FROM json_each(@workspaces)) AND status='active' ORDER BY id LIMIT 12
