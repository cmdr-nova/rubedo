-- albedo: columns id:TEXT, name:TEXT
-- The imported bots of the sessions go live with no usable token: both columns
-- take @unusable, a fresh reference to no token, whatever the import or a
-- resumed import from an older build wrote there. Name each bot, with its id,
-- for the move's report.
UPDATE discord_bots SET token=@unusable,token_ref=@unusable WHERE session IN (SELECT value FROM json_each(@sessions)) RETURNING id,name
