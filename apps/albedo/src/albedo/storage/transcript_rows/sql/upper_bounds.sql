-- albedo: columns session:TEXT,upper:INTEGER
SELECT CAST(ids.value AS TEXT) AS session,
       CAST(COALESCE((SELECT MAX(seq) FROM transcript WHERE session=ids.value),0) AS INTEGER) AS upper
FROM json_each(@sessions) AS ids
