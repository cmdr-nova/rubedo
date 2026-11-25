SELECT n.id, n.voice
FROM lcm_compaction_node n
LEFT JOIN lcm_compaction_edge e ON e.child = n.id
WHERE n.session = @session AND e.child IS NULL;
