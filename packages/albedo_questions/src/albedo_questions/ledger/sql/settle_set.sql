-- returns: SetRow
-- albedo: binds id:TEXT, answers_json:TEXT?, now:INTEGER, expected_revision:INTEGER
UPDATE question_sets
SET
  status = @status,
  answers_json = @answers_json,
  reason = @reason,
  revision = revision + 1,
  updated_at = @now,
  settled_at = @now,
  settled_via = @via
WHERE id = @id
  AND status = 'open'
  AND (@expected_revision <= 0 OR revision = @expected_revision)
RETURNING
  id AS id!, session, asker_name, target_session, target_name, title,
  blocking, status, questions_json, answers_json, reason, revision,
  created_at, updated_at, settled_at, settled_via
