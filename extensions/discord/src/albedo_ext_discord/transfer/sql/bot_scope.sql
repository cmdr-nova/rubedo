-- albedo: fragment
bot IN (SELECT id FROM discord_bots WHERE session IN (SELECT id FROM transfer_scope))
