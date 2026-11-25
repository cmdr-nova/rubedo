-- returns: NodeRow
SELECT id, depth, first_seq, last_seq, summary, cut_off, written_by
FROM lcm_compaction_node
WHERE 1 /* albedo: predicates */ AND session = @session AND id > @after_id AND id <= @upper_id
ORDER BY id
LIMIT 128;
