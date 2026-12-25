-- albedo: columns session:TEXT,upper:INTEGER,rewrite_from:INTEGER
SELECT CAST(ids.value AS TEXT) AS session,
       CAST(COALESCE((SELECT MAX(seq) FROM transcript WHERE session=ids.value),0) AS INTEGER) AS upper,
       CAST(COALESCE((SELECT MIN(seq) FROM transcript_rewrites WHERE session=ids.value),-1) AS INTEGER) AS rewrite_from
FROM json_each(@sessions) AS ids
