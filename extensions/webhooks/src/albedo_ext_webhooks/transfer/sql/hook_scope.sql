-- albedo: fragment
hook IN (SELECT id FROM webhook_hooks WHERE session IN (SELECT id FROM transfer_scope))
