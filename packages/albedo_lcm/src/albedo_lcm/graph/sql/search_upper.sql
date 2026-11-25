-- albedo: binds session:TEXT
SELECT COALESCE(MAX(id), 0) AS upper_id
FROM lcm_compaction_node
WHERE 1 /* albedo: predicates */ AND session = @session
