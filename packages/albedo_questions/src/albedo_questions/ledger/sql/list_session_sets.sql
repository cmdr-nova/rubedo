-- returns: SetRow
-- albedo: binds limit:INTEGER
SELECT
  id AS id!, session, asker_name, target_session, target_name, title,
  blocking, status, questions_json, answers_json, reason, revision,
  created_at, updated_at, settled_at, settled_via
FROM question_sets
WHERE session = @session OR target_session = @session
ORDER BY
  CASE WHEN status = 'open' THEN 0 ELSE 1 END ASC,
  created_at DESC,
  id DESC
LIMIT @limit
