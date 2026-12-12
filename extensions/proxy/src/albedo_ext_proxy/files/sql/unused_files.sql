-- returns: FileRow
SELECT id, profile, filename, mime_type, bytes, width, height, created
FROM proxy_files
WHERE last_used < @cutoff
ORDER BY last_used
LIMIT @limit
