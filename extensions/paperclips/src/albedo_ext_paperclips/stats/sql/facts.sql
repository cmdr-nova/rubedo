-- returns: FactsRow
-- albedo: binds since:INTEGER, until:INTEGER
-- albedo: columns filed:INTEGER, resolved:INTEGER
SELECT
  COALESCE(SUM(created_at >= strftime('%Y-%m-%dT%H:%M:%fZ', @since / 1000.0, 'unixepoch') AND created_at < strftime('%Y-%m-%dT%H:%M:%fZ', @until / 1000.0, 'unixepoch')), 0) AS filed,
  COALESCE(SUM(status = 'resolved' AND updated_at >= strftime('%Y-%m-%dT%H:%M:%fZ', @since / 1000.0, 'unixepoch') AND updated_at < strftime('%Y-%m-%dT%H:%M:%fZ', @until / 1000.0, 'unixepoch')), 0) AS resolved
FROM paperclips;
