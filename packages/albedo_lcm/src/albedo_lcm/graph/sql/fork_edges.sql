SELECT e.child, e.parent, e.position
FROM lcm_compaction_edge e
JOIN lcm_compaction_node p ON p.id = e.parent
WHERE p.session = @session AND p.last_seq <= @checkpoint
ORDER BY e.parent, e.position;
