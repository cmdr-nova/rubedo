-- albedo: fragment
id IN (SELECT id FROM cells WHERE session IN (SELECT id FROM transfer_scope))
