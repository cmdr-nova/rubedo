-- albedo: binds next_seq:INTEGER, old_seq:INTEGER
UPDATE lcm_compaction_node
SET first_seq = @next_seq
WHERE session = @session
  AND first_seq = @old_seq
  AND last_seq >= @next_seq
RETURNING id;
