-- returns: CrossedRow
-- albedo: columns req_created:INTEGER?, req_delivered:INTEGER?, reply_created:INTEGER?, reply_delivered:INTEGER?
SELECT
  (SELECT created_at FROM mail WHERE recipient = @recipient AND sender = @sender AND kind = 'request' AND delivered_at IS NOT NULL ORDER BY delivered_at DESC, created_at DESC, id DESC LIMIT 1) AS req_created,
  (SELECT delivered_at FROM mail WHERE recipient = @recipient AND sender = @sender AND kind = 'request' AND delivered_at IS NOT NULL ORDER BY delivered_at DESC, created_at DESC, id DESC LIMIT 1) AS req_delivered,
  (SELECT created_at FROM mail WHERE recipient = @sender AND sender = @recipient AND kind IN ('task', 'request', 'message', 'result') AND dropped_at IS NULL ORDER BY created_at DESC, id DESC LIMIT 1) AS reply_created,
  (SELECT delivered_at FROM mail WHERE recipient = @sender AND sender = @recipient AND kind IN ('task', 'request', 'message', 'result') AND dropped_at IS NULL ORDER BY created_at DESC, id DESC LIMIT 1) AS reply_delivered;
