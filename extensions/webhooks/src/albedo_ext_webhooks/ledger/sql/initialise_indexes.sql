-- albedo: script
CREATE INDEX IF NOT EXISTS webhook_deliveries_hook ON webhook_deliveries(hook,id);
CREATE INDEX IF NOT EXISTS webhook_delivered_before ON webhook_deliveries(hook,id) WHERE delivered_at IS NOT NULL;
CREATE INDEX IF NOT EXISTS webhook_received ON webhook_deliveries(received_at,id);
CREATE INDEX IF NOT EXISTS webhook_session_received ON webhook_deliveries(session,received_at,id);
DROP INDEX IF EXISTS webhook_pending;
DROP INDEX IF EXISTS webhook_deliveries_session;
