SELECT conflict.workspace AS workspace!, conflict.origin
     FROM link_migration_conflicts AS conflict
     JOIN workspace_links AS alias ON alias.workspace=conflict.workspace
     LEFT JOIN workspace_links AS origin ON origin.workspace=conflict.origin
     WHERE conflict.origin=@root OR alias.grp=(SELECT grp FROM workspace_links WHERE workspace=@root)
       OR origin.grp=(SELECT grp FROM workspace_links WHERE workspace=@root)
     ORDER BY conflict.workspace
