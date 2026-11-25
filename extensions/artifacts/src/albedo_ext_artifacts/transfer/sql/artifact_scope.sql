-- albedo: fragment
artifact IN (SELECT id FROM artifacts WHERE session IN (SELECT id FROM transfer_scope))
