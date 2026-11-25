-- returns: VoicedNodeRow
SELECT n.id, n.depth, n.first_seq, n.last_seq, n.summary, n.cut_off, n.written_by, n.voice
FROM lcm_compaction_node n
LEFT JOIN lcm_compaction_edge e ON e.child = n.id
WHERE n.session = @session AND e.child IS NULL
ORDER BY n.first_seq, n.id;
