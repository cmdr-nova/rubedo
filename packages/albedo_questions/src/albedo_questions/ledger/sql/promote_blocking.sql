-- returns: SetRow
-- albedo: binds id:TEXT, now:INTEGER
UPDATE question_sets
SET
  blocking = 1,
  revision = revision + 1,
  updated_at = @now
WHERE id = @id
  AND session = @session
  AND status = 'open'
RETURNING
  id AS id!, session, asker_name, target_session, target_name, title,
  blocking, status, questions_json, answers_json, reason, revision,
  created_at, updated_at, settled_at, settled_via
