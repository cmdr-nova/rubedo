SELECT * FROM honcho_outbox WHERE session=@session ORDER BY seq,part LIMIT 1
