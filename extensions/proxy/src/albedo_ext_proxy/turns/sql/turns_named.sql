-- returns: TurnRow
SELECT token, state FROM proxy_turns
WHERE token IN (SELECT value FROM json_each(CAST(@tokens AS TEXT)))
