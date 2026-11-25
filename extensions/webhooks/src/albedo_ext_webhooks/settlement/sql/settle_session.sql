-- returns: SettlementRow
SELECT id AS id!,hook AS hook!,received_at AS received_at!,CAST(delivered_at IS NULL AS INTEGER) AS waiting! FROM webhook_deliveries WHERE session=@session AND (received_at,id)>(@received,@id) ORDER BY received_at,id LIMIT @limit
