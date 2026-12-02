-- returns: SetRow
-- albedo: binds target_session:TEXT?, blocking:INTEGER, now:INTEGER
INSERT INTO question_sets(
  id, session, asker_name, target_session, target_name, title,
  blocking, status, questions_json, answers_json, reason, revision,
  created_at, updated_at, settled_at
) VALUES(
  @id, @session, @asker_name, @target_session, @target_name, @title,
  @blocking, 'open', @questions_json, NULL, '', 1,
  @now, @now, NULL
)
RETURNING
  id AS id!, session, asker_name, target_session, target_name, title,
  blocking, status, questions_json, answers_json, reason, revision,
  created_at, updated_at, settled_at, settled_via
