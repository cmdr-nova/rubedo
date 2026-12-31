-- albedo: binds pairs:TEXT
-- albedo: columns seq:INTEGER
-- `pairs` lists each row to link, the originals too, with its body's id.
UPDATE transcript SET payload_id=r.original, payload=X''
FROM (
  SELECT json_extract(value,'$[0]') AS seq, json_extract(value,'$[1]') AS original
  FROM json_each(@pairs)
) AS r
WHERE transcript.seq=r.seq AND transcript.payload_id IS NULL
  AND transcript.payload=(SELECT payload FROM transcript_bodies WHERE id=r.original)
RETURNING transcript.seq;
