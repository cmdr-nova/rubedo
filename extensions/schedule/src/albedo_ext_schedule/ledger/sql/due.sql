-- returns: JobRow
SELECT id,session,kind,prompt,next_at,every_seconds AS every?,revision,created_at AS created_at?,updated_at AS updated_at? FROM schedules WHERE next_at<=@time ORDER BY next_at
