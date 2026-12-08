-- returns: StartRow
SELECT DISTINCT session, first_seq
FROM lcm_compaction_node
UNION
SELECT DISTINCT session, first_seq
FROM lcm_pending_memory
ORDER BY session, first_seq;
