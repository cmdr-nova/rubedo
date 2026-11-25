-- returns: ReceiptRow
SELECT id AS id!,hook AS hook!,session,received_at,delivered_at,attempts,last_error AS deferral? FROM webhook_deliveries WHERE id IN (SELECT value FROM json_each(@ids)) ORDER BY id
