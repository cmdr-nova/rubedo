UPDATE lcm_compaction_state
SET last_seq = (
  SELECT MAX(last_seq) FROM lcm_compaction_node WHERE session = @session AND depth = 0
)
WHERE session = @session;
