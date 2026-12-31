-- albedo: binds packed:BLOB, hashes:BLOB, read:BLOB, bodies:BLOB, links:TEXT
-- `links` lists where each cell's bytes are in the blobs. A link whose cell or
-- transcript row changed since both were read is left out.
UPDATE cells SET payload=substr(@packed,l.new_at,l.new_size), output_seq=l.seq,
  output_hash=substr(@hashes,l.hash_at,l.hash_size)
FROM (
  SELECT json_extract(value,'$[0]') AS id, json_extract(value,'$[1]') AS session,
         json_extract(value,'$[2]') AS seq,
         json_extract(value,'$[3]') AS new_at, json_extract(value,'$[4]') AS new_size,
         json_extract(value,'$[5]') AS hash_at, json_extract(value,'$[6]') AS hash_size,
         json_extract(value,'$[7]') AS old_at, json_extract(value,'$[8]') AS old_size,
         json_extract(value,'$[9]') AS body_at, json_extract(value,'$[10]') AS body_size
  FROM json_each(@links)
) AS l
WHERE cells.id=l.id AND cells.session=l.session AND cells.output_hash IS NULL
  AND cells.payload=substr(@read,l.old_at,l.old_size)
  AND (SELECT t.body FROM transcript_contents t WHERE t.seq=l.seq)
    =substr(@bodies,l.body_at,l.body_size);
