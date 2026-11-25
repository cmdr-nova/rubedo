-- returns: NodeRow
SELECT id, depth, first_seq, last_seq, summary, cut_off, written_by
FROM lcm_compaction_node INDEXED BY lcm_compaction_node_session
WHERE session = @session AND first_seq >= @first_seq AND last_seq <= @last_seq
  AND id > @after_id AND id <= @upper_id
ORDER BY id
LIMIT 128;
