-- returns: SetRow
-- albedo: binds id:TEXT
SELECT
  id AS id!, session, asker_name, target_session, target_name, title,
  blocking, status, questions_json, answers_json, reason, revision,
  created_at, updated_at, settled_at, settled_via
FROM question_sets
WHERE id = @id
