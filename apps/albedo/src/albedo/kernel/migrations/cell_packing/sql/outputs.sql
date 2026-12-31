-- albedo: binds after:INTEGER, through:INTEGER, limit:INTEGER, bytes:INTEGER
-- albedo: columns seq:INTEGER, session:TEXT, payload:BLOB
SELECT seq, session, CAST(body AS BLOB) AS payload FROM transcript_contents
WHERE seq IN (
  SELECT seq FROM (
    SELECT seq, size, SUM(size) OVER (ORDER BY seq) AS through FROM (
      SELECT seq, COALESCE(raw_bytes,length(payload)) AS size FROM transcript
      WHERE seq>@after AND seq<=@through AND row_class='other'
        AND COALESCE(raw_bytes,length(payload))>=512
      ORDER BY seq LIMIT @limit
    )
  ) WHERE through - size < @bytes
) ORDER BY seq
