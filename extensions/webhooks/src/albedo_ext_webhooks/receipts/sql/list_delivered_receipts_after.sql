-- returns: ReceiptRow
SELECT id AS id!,hook AS hook!,session,received_at,delivered_at,attempts,last_error AS deferral? FROM webhook_deliveries WHERE hook=@hook AND delivered_at IS NOT NULL AND id>@after ORDER BY id LIMIT @limit
