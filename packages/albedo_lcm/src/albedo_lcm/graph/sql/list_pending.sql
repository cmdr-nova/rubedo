SELECT id, first_seq, last_seq, summary, cut_off, written_by
FROM lcm_pending_memory
WHERE session = @session
ORDER BY first_seq, id;
