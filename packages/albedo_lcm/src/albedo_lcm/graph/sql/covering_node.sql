SELECT n.id
FROM lcm_compaction_node n
WHERE n.session = @session
  AND n.first_seq <= @seq
  AND n.last_seq >= @seq
  AND NOT EXISTS (
    SELECT 1 FROM lcm_compaction_edge e WHERE e.child = n.id
  )
ORDER BY n.first_seq, n.id
LIMIT 1;
