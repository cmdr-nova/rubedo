DELETE FROM lcm_compaction_state
WHERE session = @session AND NOT EXISTS (
  SELECT 1 FROM lcm_compaction_node WHERE session = @session AND depth = 0
);
