SELECT session, kernel AS kernel!, run_dir, cwd,
-- albedo: include owned_json.sql.inc
, orphaned_at
FROM kernel_orphans ORDER BY orphaned_at DESC, rowid DESC
