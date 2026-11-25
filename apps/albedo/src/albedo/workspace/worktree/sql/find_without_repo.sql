-- returns: WorktreeRow
SELECT id AS id!, name, path, workspace, repo, origin, kind, revision, branch, session
FROM worktrees
WHERE id=@key OR path=@path OR workspace=@path OR name=@key ORDER BY id=@key DESC, repo=NULL DESC LIMIT 1
