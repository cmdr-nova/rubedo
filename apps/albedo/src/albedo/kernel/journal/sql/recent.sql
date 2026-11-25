-- returns: CellRow
SELECT id AS id!, session AS session!, source, payload, started, parent FROM cells
WHERE session = @session ORDER BY rowid DESC LIMIT @limit;
