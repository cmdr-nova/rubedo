SELECT first_seq, last_seq, summary, cut_off, written_by
FROM lcm_pending_memory
WHERE session = @session AND last_seq <= @checkpoint
ORDER BY first_seq, id;
