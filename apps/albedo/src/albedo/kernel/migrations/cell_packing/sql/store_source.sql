-- albedo: binds position:INTEGER, expected:TEXT
UPDATE cells SET source='', source_frame=@frame
WHERE rowid = (@position + 0) AND source_frame IS NULL AND source=@expected
