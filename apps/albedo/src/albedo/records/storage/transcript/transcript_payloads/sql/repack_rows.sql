-- albedo: binds packed:BLOB, read:BLOB, rows:TEXT
-- One statement for a page, since binding each row costs more than writing it.
-- `rows` lists where each row's new and old bytes are in the two blobs. A row
-- that changed since it was read already holds what its writer stored.
UPDATE transcript SET payload=substr(@packed,r.new_at,r.new_size), raw_bytes=r.raw_bytes
FROM (
  SELECT json_extract(value,'$[0]') AS seq, json_extract(value,'$[1]') AS raw_bytes,
         json_extract(value,'$[2]') AS new_at, json_extract(value,'$[3]') AS new_size,
         json_extract(value,'$[4]') AS old_at, json_extract(value,'$[5]') AS old_size
  FROM json_each(@rows)
) AS r
WHERE transcript.seq=r.seq AND transcript.payload_id IS NULL
  AND transcript.payload=substr(@read,r.old_at,r.old_size);
