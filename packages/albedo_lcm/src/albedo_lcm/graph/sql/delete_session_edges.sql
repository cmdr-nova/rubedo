DELETE FROM lcm_compaction_edge
WHERE child IN (
  SELECT id FROM lcm_compaction_node WHERE session = @session
)
OR parent IN (
  SELECT id FROM lcm_compaction_node WHERE session = @session
);
