-- returns: ItemRow
INSERT INTO work(cwd,title,notes,parent,session,run) VALUES(@cwd,@title,@notes,@parent,@session,@run) RETURNING id,title,notes,status,parent,session,run,revision,cwd,created_at,updated_at
