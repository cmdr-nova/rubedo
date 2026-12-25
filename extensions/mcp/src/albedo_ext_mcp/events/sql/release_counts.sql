-- albedo: columns event_subscriptions:INTEGER,pending_batches:INTEGER,due_polls:INTEGER,paused_events:INTEGER,truncated_events:INTEGER,channel_subscriptions:INTEGER,resource_subscriptions:INTEGER
SELECT
  (SELECT COUNT(*) FROM mcp_event_subscriptions)+(SELECT COUNT(*) FROM mcp_editor_event_subscriptions) AS event_subscriptions,
  (SELECT COUNT(*) FROM mcp_event_subscriptions WHERE pending IS NOT NULL)+(SELECT COUNT(*) FROM mcp_editor_event_subscriptions WHERE pending IS NOT NULL) AS pending_batches,
  (SELECT COUNT(*) FROM mcp_event_subscriptions WHERE status='active' AND next_at<=@now)+(SELECT COUNT(*) FROM mcp_editor_event_subscriptions WHERE status='active' AND next_at<=@now) AS due_polls,
  (SELECT COUNT(*) FROM mcp_event_subscriptions WHERE status='paused')+(SELECT COUNT(*) FROM mcp_editor_event_subscriptions WHERE status='paused') AS paused_events,
  (SELECT COUNT(*) FROM mcp_event_subscriptions WHERE truncated!=0)+(SELECT COUNT(*) FROM mcp_editor_event_subscriptions WHERE truncated!=0) AS truncated_events,
  (SELECT COUNT(*) FROM mcp_channel_subscriptions)+(SELECT COUNT(*) FROM mcp_editor_channel_subscriptions) AS channel_subscriptions,
  (SELECT COUNT(*) FROM mcp_resource_subscriptions)+(SELECT COUNT(*) FROM mcp_editor_resource_subscriptions) AS resource_subscriptions
