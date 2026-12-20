-- albedo: binds since:INTEGER, until:INTEGER
SELECT COUNT(*) AS asked FROM question_sets
WHERE created_at >= @since AND created_at < @until;
