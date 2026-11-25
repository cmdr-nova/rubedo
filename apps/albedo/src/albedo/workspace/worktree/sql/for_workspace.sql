-- returns: WorktreeRow
SELECT id AS id!, name, path, workspace, repo, origin, kind, revision, branch, session
FROM worktrees
WHERE workspace=@path OR path=@path OR instr(@path, path || '/') = 1 LIMIT 1
