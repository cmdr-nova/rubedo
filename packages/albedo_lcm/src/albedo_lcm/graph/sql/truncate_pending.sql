DELETE FROM lcm_pending_memory
WHERE session = @session AND last_seq > @keep_through;
