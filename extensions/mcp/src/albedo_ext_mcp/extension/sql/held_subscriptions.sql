-- albedo: binds session:TEXT
-- albedo: columns editor:INTEGER, configured:INTEGER
SELECT
 EXISTS(SELECT 1 FROM mcp_editor_event_subscriptions WHERE session=@session)
 OR EXISTS(SELECT 1 FROM mcp_editor_channel_subscriptions WHERE session=@session)
 OR EXISTS(SELECT 1 FROM mcp_editor_resource_subscriptions WHERE session=@session) AS editor,
 EXISTS(SELECT 1 FROM mcp_event_subscriptions WHERE session=@session)
 OR EXISTS(SELECT 1 FROM mcp_channel_subscriptions WHERE session=@session)
 OR EXISTS(SELECT 1 FROM mcp_resource_subscriptions WHERE session=@session) AS configured
