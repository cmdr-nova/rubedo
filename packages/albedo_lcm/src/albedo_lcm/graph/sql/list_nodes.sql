SELECT n.id, n.depth, n.first_seq, n.last_seq, n.summary, n.cut_off, n.written_by,
       CAST(NOT EXISTS (
         SELECT 1 FROM lcm_compaction_edge e WHERE e.child = n.id
       ) AS INTEGER) AS frontier
FROM lcm_compaction_node n
WHERE n.session = @session
ORDER BY n.id
LIMIT @page_limit OFFSET @page_offset;
