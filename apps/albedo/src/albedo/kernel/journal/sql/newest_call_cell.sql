-- returns: CellRow
SELECT id AS id!, session AS session!, source, payload, started, parent FROM cells
WHERE id = (SELECT id FROM cells WHERE id = @base OR (id >= @lower AND id < @upper) ORDER BY rowid DESC LIMIT 1);
