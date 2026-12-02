-- returns: SetRow
-- albedo: binds limit:INTEGER
SELECT
  id AS id!, session, asker_name, target_session, target_name, title,
  blocking, status, questions_json, answers_json, reason, revision,
  created_at, updated_at, settled_at, settled_via
FROM question_sets
WHERE session = @session AND target_session IS NULL AND status = 'open'
ORDER BY blocking DESC, created_at ASC, id ASC
LIMIT @limit
