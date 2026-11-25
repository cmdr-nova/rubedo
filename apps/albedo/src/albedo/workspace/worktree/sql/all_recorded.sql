-- returns: WorktreeRow
SELECT id AS id!, name, path, workspace, repo, origin, kind, revision, branch, session
FROM worktrees
ORDER BY created_at DESC, name ASC
