-- returns: SetRow
-- albedo: binds limit:INTEGER
SELECT
  id AS id!, session, asker_name, target_session, target_name, title,
  blocking, status, questions_json, answers_json, reason, revision,
  created_at, updated_at, settled_at, settled_via
FROM question_sets
WHERE session = @session AND target_session IS NULL
ORDER BY
  CASE WHEN status = 'open' THEN 0 ELSE 1 END ASC,
  blocking DESC,
  created_at DESC,
  id DESC
LIMIT @limit
