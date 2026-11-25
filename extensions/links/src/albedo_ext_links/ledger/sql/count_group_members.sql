SELECT CAST(max(1,(SELECT count(*) FROM workspace_links WHERE grp=(SELECT grp FROM workspace_links WHERE workspace=@workspace))) AS INTEGER) AS value!
