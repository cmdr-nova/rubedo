-- returns: FactsRow
-- albedo: binds since:INTEGER, until:INTEGER
-- albedo: columns created:INTEGER, versions:INTEGER
SELECT
  (SELECT COUNT(*) FROM artifacts WHERE created_at >= @since AND created_at < @until) AS created,
  (SELECT COUNT(*) FROM artifact_versions WHERE created_at >= @since AND created_at < @until) AS versions;
