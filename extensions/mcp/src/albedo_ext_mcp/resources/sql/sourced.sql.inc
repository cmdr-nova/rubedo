SELECT 'configured' AS source,session,server,uri,status,detail,created_at FROM mcp_resource_subscriptions
UNION ALL
SELECT 'editor' AS source,session,server,uri,status,detail,created_at FROM mcp_editor_resource_subscriptions
