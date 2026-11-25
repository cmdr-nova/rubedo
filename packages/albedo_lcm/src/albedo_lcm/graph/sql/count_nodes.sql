SELECT COUNT(*) AS count
FROM lcm_compaction_node
WHERE session = @session;
