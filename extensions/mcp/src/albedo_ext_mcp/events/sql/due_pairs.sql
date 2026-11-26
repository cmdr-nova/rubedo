-- returns: DuePairRow
SELECT DISTINCT session AS session,server AS server FROM mcp_event_subscriptions WHERE status='active' AND next_at<=@now ORDER BY session,server LIMIT 4096
