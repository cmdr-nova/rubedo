-- returns: ActivePairRow
SELECT DISTINCT session AS session,server AS server FROM mcp_event_subscriptions WHERE status='active' ORDER BY session,server LIMIT 4096
