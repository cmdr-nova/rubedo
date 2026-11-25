SELECT seq,CAST(frame AS TEXT) FROM kernel_outbox WHERE session=? AND kernel=? ORDER BY seq
