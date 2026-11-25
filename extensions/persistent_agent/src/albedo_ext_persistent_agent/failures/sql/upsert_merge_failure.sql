INSERT INTO persistent_agent_failed_merge(session,nodes,failed_ms) VALUES(@session,@nodes_key,@now) ON CONFLICT(session,nodes) DO UPDATE SET failed_ms=excluded.failed_ms
