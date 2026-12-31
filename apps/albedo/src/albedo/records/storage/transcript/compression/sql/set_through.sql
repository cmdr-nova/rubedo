-- Rows written from now on are stored compressed.
UPDATE history_compression_passes
SET through=COALESCE(CASE name
  WHEN 'sources' THEN (SELECT MAX(rowid) FROM cells)
  ELSE (SELECT MAX(seq) FROM transcript) END, 0)
WHERE finished=0;
