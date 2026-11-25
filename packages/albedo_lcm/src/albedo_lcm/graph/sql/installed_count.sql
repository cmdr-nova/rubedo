SELECT COUNT(*) AS count
FROM sqlite_schema
WHERE type = 'table' AND name = 'lcm_compaction_node';
