-- albedo: binds limit:INTEGER, offset:INTEGER
SELECT workspace AS workspace! FROM workspace_links WHERE grp=(SELECT grp FROM workspace_links WHERE workspace=@workspace) ORDER BY workspace=@workspace DESC,linked_at,workspace LIMIT @limit OFFSET @offset
