-- returns: JobRow
INSERT INTO schedules(session,kind,prompt,next_at,every_seconds,created_at,updated_at) VALUES(@session,@kind,@prompt,@next_at,@every,strftime('%Y-%m-%dT%H:%M:%fZ','now'),strftime('%Y-%m-%dT%H:%M:%fZ','now')) RETURNING id,session,kind,prompt,next_at,every_seconds AS every?,revision,created_at AS created_at?,updated_at AS updated_at?
