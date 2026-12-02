-- returns: CardRow
-- albedo: binds limit:INTEGER
SELECT c.set_id AS set_id!, c.bot, c.channel_id, c.message_id, c.draft, c.open, b.session, b.owner_id
FROM discord_question_cards c JOIN discord_bots b ON b.id = c.bot
WHERE c.open = 1
ORDER BY c.set_id
LIMIT @limit
