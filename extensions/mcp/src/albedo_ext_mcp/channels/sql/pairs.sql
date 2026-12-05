-- returns: PairRow
SELECT session AS session!,server AS server! FROM mcp_channel_subscriptions ORDER BY session,server LIMIT 4096
