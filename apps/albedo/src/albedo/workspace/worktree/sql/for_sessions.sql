-- returns: WorktreeRow
-- albedo: binds sessions:TEXT, paths:TEXT
SELECT id AS id!, name, path, workspace, repo, origin, kind, revision, branch, session
FROM worktrees
WHERE session IN (SELECT value FROM json_each(CAST(@sessions AS TEXT)))
  OR workspace IN (SELECT value FROM json_each(CAST(@paths AS TEXT)))
  OR path IN (SELECT value FROM json_each(CAST(@paths AS TEXT)))
  OR (
    path <> ''
    AND EXISTS (
      SELECT 1 FROM json_each(CAST(@paths AS TEXT)) AS p
      WHERE instr(p.value, worktrees.path || '/') = 1
    )
  );
