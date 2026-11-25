SELECT workspace AS workspace!
FROM workspace_links
WHERE workspace <> @root
  AND grp = (SELECT grp FROM workspace_links WHERE workspace = @root)
ORDER BY linked_at, workspace;
