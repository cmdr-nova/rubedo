-- albedo: binds after:INTEGER, through:INTEGER, limit:INTEGER, bytes:INTEGER
-- albedo: columns position:INTEGER, source:TEXT
SELECT CAST(rowid AS INTEGER) AS position!, source FROM cells
WHERE rowid IN (
  SELECT position FROM (
    SELECT position, size, SUM(size) OVER (ORDER BY position) AS through FROM (
      SELECT rowid AS position, octet_length(source) AS size FROM cells
      WHERE rowid > (@after + 0) AND rowid <= (@through + 0)
        AND source_frame IS NULL AND octet_length(source)>=512
      ORDER BY rowid LIMIT @limit
    )
  ) WHERE through - size < @bytes
) ORDER BY rowid;
