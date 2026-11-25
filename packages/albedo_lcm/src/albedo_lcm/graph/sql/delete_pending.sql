DELETE FROM lcm_pending_memory
WHERE session = @session AND id = @id;
