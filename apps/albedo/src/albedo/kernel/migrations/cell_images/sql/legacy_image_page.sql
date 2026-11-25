-- albedo: binds after:INTEGER
SELECT CAST(rowid AS INTEGER) AS row_id!, payload AS payload!
FROM cells
WHERE rowid > (@after + 0) AND payload IS NOT NULL AND instr(payload, CAST('image' AS BLOB)) > 0
ORDER BY rowid LIMIT 16;
