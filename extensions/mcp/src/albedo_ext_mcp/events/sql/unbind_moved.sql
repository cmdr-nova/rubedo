-- albedo: binds detail:TEXT
-- albedo: columns id:TEXT
UPDATE mcp_editor_event_subscriptions
SET fingerprint='',detail=CASE WHEN status='active' THEN @detail ELSE detail END
WHERE session=@session
RETURNING id
