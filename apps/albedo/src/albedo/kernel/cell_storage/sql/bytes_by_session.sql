-- returns: CellBytesRow
-- albedo: columns session:TEXT?, bytes:INTEGER
SELECT c.session, COALESCE(SUM(octet_length(c.source) + COALESCE(LENGTH(c.payload), 0)), 0) AS bytes
FROM cells c
GROUP BY c.session;
