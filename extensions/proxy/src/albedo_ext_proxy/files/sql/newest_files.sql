-- returns: FileRow
SELECT id, profile, filename, mime_type, bytes, width, height, created
FROM proxy_files
ORDER BY created DESC, id DESC
LIMIT @limit
