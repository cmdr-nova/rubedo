INSERT INTO artifact_state(artifact,state,updated_at) VALUES(@id,@text,@updated_at) ON CONFLICT(artifact) DO UPDATE SET state=excluded.state,updated_at=excluded.updated_at
