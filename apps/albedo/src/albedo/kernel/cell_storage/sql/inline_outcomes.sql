-- albedo: binds wanted:TEXT
-- albedo: columns position:INTEGER, payload:BLOB
-- `wanted` lists cell ids with their sessions; `position` is the place in it.
SELECT w.key AS position, c.payload AS payload
FROM json_each(@wanted) w JOIN cells c ON c.id=json_extract(w.value,'$[0]')
WHERE c.session=json_extract(w.value,'$[1]') AND c.payload IS NOT NULL
  AND c.output_hash IS NULL
ORDER BY w.key
