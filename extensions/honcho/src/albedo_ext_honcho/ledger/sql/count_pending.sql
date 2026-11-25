-- albedo: columns pending:INTEGER
SELECT COUNT(*) AS pending FROM honcho_outbox WHERE session=@session
