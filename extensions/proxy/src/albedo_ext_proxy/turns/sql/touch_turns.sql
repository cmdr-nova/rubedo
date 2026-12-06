UPDATE proxy_turns SET last_used = @now
WHERE token IN (SELECT value FROM json_each(CAST(@tokens AS TEXT)))
  AND last_used < @stale
