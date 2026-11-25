-- albedo: binds orphaned_at:INTEGER
INSERT OR IGNORE INTO kernel_orphans(
  kernel, session, run_dir, cwd, pid, pgid, leader, groups, home, orphaned_at, announced
)
SELECT @kernel, @session, @run_dir, @cwd,
       json_extract(@owned, '$.pid'), json_extract(@owned, '$.pgid'),
       json_extract(@owned, '$.leader'), json_extract(@owned, '$.groups'),
       @home, @orphaned_at, 1
WHERE NOT EXISTS (SELECT 1 FROM kernel_links WHERE run_dir = @run_dir)
  AND NOT EXISTS (SELECT 1 FROM kernel_stages WHERE run_dir = @run_dir)
  AND NOT EXISTS (SELECT 1 FROM kernel_orphans WHERE run_dir = @run_dir);
