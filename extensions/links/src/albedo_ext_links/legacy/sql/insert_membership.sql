-- albedo: binds workspace:TEXT, grp:INTEGER, linked_at:TEXT
INSERT INTO workspace_links(workspace,grp,linked_at) SELECT @workspace,@grp,@linked_at WHERE NOT EXISTS (SELECT 1 FROM workspace_links WHERE workspace=@workspace)
