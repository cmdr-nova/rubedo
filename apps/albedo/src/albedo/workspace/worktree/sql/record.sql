INSERT INTO worktrees(id,name,path,workspace,repo,origin,kind,revision,branch,session,created_by,created_at)
     VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
     ON CONFLICT(id) DO UPDATE SET
       path=excluded.path,
       workspace=excluded.workspace,
       origin=excluded.origin,
       kind=excluded.kind,
       revision=COALESCE(excluded.revision,worktrees.revision),
       branch=COALESCE(excluded.branch,worktrees.branch),
       session=COALESCE(excluded.session,worktrees.session)
