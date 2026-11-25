INSERT OR IGNORE INTO breaking_migrations (name, recorded_at)
SELECT CAST(@name AS TEXT), unixepoch() WHERE @name IS NOT NULL;
