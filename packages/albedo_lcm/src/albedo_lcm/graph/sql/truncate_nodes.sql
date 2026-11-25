DELETE FROM lcm_compaction_node
WHERE session = @session AND last_seq > @keep_through;
