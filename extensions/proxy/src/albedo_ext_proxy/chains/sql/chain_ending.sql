-- returns: ChainRow
WITH RECURSIVE chain(id, depth) AS (
  SELECT @id, 0
  UNION ALL
  SELECT r.previous, chain.depth + 1
  FROM proxy_responses AS r JOIN chain ON r.id = chain.id
  WHERE r.previous IS NOT NULL AND r.last_used >= @cutoff
)
SELECT r.id, r.previous, r.profile, r.system, r.fingerprint, r.thread,
  r.input, r.output
FROM chain JOIN proxy_responses AS r ON r.id = chain.id
WHERE r.last_used >= @cutoff
ORDER BY chain.depth DESC
