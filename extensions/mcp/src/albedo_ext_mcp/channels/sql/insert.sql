-- returns: ChannelRow
INSERT INTO mcp_channel_subscriptions(session,server,created_at)
VALUES(@session,@server,@created_at)
RETURNING session AS session!,server AS server!,status AS status!,detail,created_at AS created_at!
