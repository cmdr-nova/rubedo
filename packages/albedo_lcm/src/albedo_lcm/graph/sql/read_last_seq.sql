SELECT last_seq
FROM lcm_compaction_state
WHERE session = @session;
