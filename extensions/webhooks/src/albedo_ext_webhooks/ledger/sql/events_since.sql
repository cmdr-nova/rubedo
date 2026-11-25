-- albedo: binds since:REAL
SELECT hook,event_key AS event_key!,id AS id! FROM webhook_deliveries WHERE event_key IS NOT NULL AND session IN (SELECT value FROM json_each(@sessions)) AND received_at>=strftime('%Y-%m-%dT%H:%M:%fZ',@since,'unixepoch')
