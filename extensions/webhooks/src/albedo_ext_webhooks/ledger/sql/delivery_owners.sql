SELECT id AS id!,hook AS hook! FROM webhook_deliveries WHERE hook IN (SELECT value FROM json_each(@hooks)) AND id IN (SELECT value FROM json_each(@ids))
