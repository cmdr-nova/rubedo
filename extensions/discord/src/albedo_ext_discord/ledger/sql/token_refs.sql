-- The token column of every bot, a staged-secret reference or a legacy token,
-- with the marker that tells which.
SELECT id AS id!,token,token_ref FROM discord_bots
