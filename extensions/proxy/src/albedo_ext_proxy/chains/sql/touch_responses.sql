UPDATE proxy_responses SET last_used = @now
WHERE id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)))
  AND last_used < @stale
