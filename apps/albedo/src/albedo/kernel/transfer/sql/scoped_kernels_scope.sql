-- albedo: fragment
kernel IN (SELECT kernel FROM kernel_links WHERE session IN (SELECT id FROM transfer_scope) UNION SELECT kernel FROM kernel_stages WHERE session IN (SELECT id FROM transfer_scope) UNION SELECT kernel FROM kernel_outbox WHERE session IN (SELECT id FROM transfer_scope) UNION SELECT kernel FROM kernel_orphans WHERE session IN (SELECT id FROM transfer_scope))
