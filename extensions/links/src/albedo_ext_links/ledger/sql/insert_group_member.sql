INSERT INTO workspace_links(workspace,grp) VALUES(@member,@target) ON CONFLICT(workspace) DO NOTHING
