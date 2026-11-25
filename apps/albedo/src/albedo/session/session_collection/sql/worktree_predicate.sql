-- albedo: fragment
AND EXISTS (
  SELECT 1 FROM worktrees
  WHERE workspace = s.cwd OR path = s.cwd OR instr(s.cwd, path || '/') = 1
) = ?
