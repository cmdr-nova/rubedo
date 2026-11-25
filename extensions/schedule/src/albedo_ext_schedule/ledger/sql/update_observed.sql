-- returns: JobRow
UPDATE schedules SET kind=@kind,prompt=@prompt,next_at=@next_at,every_seconds=@every,revision=revision+1,updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE id=@id AND revision=@revision RETURNING id,session,kind,prompt,next_at,every_seconds AS every?,revision,created_at AS created_at?,updated_at AS updated_at?
