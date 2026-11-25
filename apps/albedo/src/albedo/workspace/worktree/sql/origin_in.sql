SELECT origin FROM worktrees WHERE workspace=?1 OR path=?1 OR instr(?1, path || '/') = 1 LIMIT 1
