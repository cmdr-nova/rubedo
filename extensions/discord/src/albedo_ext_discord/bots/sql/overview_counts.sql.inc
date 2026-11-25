,CAST((SELECT count(*) FROM discord_channels c WHERE c.bot=b.id) AS INTEGER) AS channels!,
CAST((SELECT count(*) FROM discord_allowed a WHERE a.bot=b.id) AS INTEGER) AS allowed!,
CAST((SELECT count(*) FROM discord_requests r WHERE r.bot=b.id) AS INTEGER) AS requests!
