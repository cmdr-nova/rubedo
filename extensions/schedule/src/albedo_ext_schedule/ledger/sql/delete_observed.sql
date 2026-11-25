-- returns: JobRow
DELETE FROM schedules WHERE id=@id AND revision=@revision RETURNING id,session,kind,prompt,next_at,every_seconds AS every?,revision,created_at AS created_at?,updated_at AS updated_at?
