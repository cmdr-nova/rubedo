-- albedo: columns server:TEXT
INSERT INTO /* albedo: identifier */ mcp_channel_subscriptions /* albedo: end identifier */(session,server,created_at)
VALUES(@session,@server,@created_at)
RETURNING server
