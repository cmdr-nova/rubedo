-- returns: JobRow
SELECT id,session,kind,prompt,next_at,every_seconds AS every?,revision,created_at AS created_at?,updated_at AS updated_at? FROM schedules WHERE session=@session ORDER BY next_at LIMIT @limit
