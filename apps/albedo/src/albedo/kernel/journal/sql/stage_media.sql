-- albedo: binds receipt:TEXT, payload:BLOB, expires_at:INTEGER, cell_limit:INTEGER, bytes_limit:INTEGER
INSERT INTO cell_host_media(receipt, session, cell, payload, expires_at)
SELECT @receipt, @session, @cell, @payload, @expires_at
FROM cells WHERE id = @cell AND session = @session AND started = 1 AND status = 'saved'
AND (SELECT count(*) FROM cell_host_media WHERE cell = @cell) < @cell_limit
AND (SELECT coalesce(sum(length(payload)), 0) FROM cell_host_media WHERE session = @session)
    + length(@payload) <= @bytes_limit
RETURNING receipt AS receipt!;
