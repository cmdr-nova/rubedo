-- albedo: fragment
child IN (SELECT id FROM lcm_compaction_node WHERE session IN (SELECT id FROM transfer_scope))
