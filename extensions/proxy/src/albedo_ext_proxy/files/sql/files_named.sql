-- returns: FileRow
SELECT id, profile, filename, mime_type, bytes, width, height, created
FROM proxy_files
WHERE id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)))
