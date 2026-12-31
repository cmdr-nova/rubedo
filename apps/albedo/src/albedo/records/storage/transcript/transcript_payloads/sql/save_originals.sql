-- albedo: binds pairs:TEXT
INSERT OR IGNORE INTO transcript_bodies(id,payload)
SELECT seq, payload FROM transcript
WHERE payload_id IS NULL
  AND seq IN (SELECT json_extract(value,'$[1]') FROM json_each(@pairs));
