-- albedo: binds next_seq:INTEGER, old_seq:INTEGER
UPDATE lcm_pending_memory
SET first_seq = @next_seq
WHERE session = @session
  AND first_seq = @old_seq
  AND last_seq >= @next_seq
RETURNING id;
