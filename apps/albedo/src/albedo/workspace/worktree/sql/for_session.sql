-- returns: WorktreeRow
SELECT id AS id!, name, path, workspace, repo, origin, kind, revision, branch, session
FROM worktrees
WHERE session=@session OR workspace=@path OR path=@path OR instr(@path, path || '/') = 1 ORDER BY session=@session DESC LIMIT 1
