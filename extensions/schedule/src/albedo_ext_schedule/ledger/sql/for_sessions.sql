-- returns: JobRow
SELECT id,session,kind,prompt,next_at,every_seconds AS every?,revision,created_at AS created_at?,updated_at AS updated_at? FROM schedules WHERE session IN (SELECT value FROM json_each(@sessions_json)) ORDER BY id
