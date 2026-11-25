-- returns: NodeRow
SELECT id, depth, first_seq, last_seq, summary, cut_off, written_by
FROM lcm_compaction_node
WHERE session = @session AND id = @id;
