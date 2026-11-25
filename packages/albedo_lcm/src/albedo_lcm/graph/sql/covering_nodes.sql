-- albedo: binds seqs:TEXT
-- albedo: columns seq:INTEGER, node:INTEGER?
WITH requested AS (
  SELECT CAST(value AS INTEGER) AS seq FROM json_each(@seqs)
), frontier AS MATERIALIZED (
  SELECT n.id, n.first_seq, n.last_seq
  FROM lcm_compaction_node n
  WHERE n.session = @session
    AND n.first_seq <= (SELECT max(seq) FROM requested)
    AND n.last_seq >= (SELECT min(seq) FROM requested)
    AND NOT EXISTS (
      SELECT 1 FROM lcm_compaction_edge e WHERE e.child = n.id
    )
)
SELECT seq, (
  SELECT id FROM frontier
  WHERE first_seq <= requested.seq AND last_seq >= requested.seq
  ORDER BY first_seq, id
  LIMIT 1
) AS node
FROM requested;
