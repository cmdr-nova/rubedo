-- returns: ChannelRow
SELECT session AS session!,server AS server!,status AS status!,detail,created_at AS created_at! FROM mcp_channel_subscriptions WHERE session=@session ORDER BY server LIMIT 64
