-- returns: NodeRow
SELECT n.id, n.depth, n.first_seq, n.last_seq, n.summary, n.cut_off, n.written_by
FROM lcm_compaction_node n
JOIN lcm_compaction_edge e ON e.child = n.id
WHERE e.parent = @parent
ORDER BY e.position;
