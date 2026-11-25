SELECT EXISTS(SELECT 1 FROM honcho_receipts WHERE session=@session UNION ALL SELECT 1 FROM honcho_outbox WHERE session=@session AND attempted=1) AS has_sent
