SELECT 'configured' AS source,session,server,status,detail,created_at FROM mcp_channel_subscriptions
UNION ALL
SELECT 'editor' AS source,session,server,status,detail,created_at FROM mcp_editor_channel_subscriptions
