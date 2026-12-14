-- albedo: binds now:INTEGER, session:TEXT, detail:TEXT
-- albedo: columns server:TEXT
UPDATE mcp_editor_event_subscriptions SET next_at=@now WHERE session=@session AND status='active' AND detail=@detail RETURNING server
