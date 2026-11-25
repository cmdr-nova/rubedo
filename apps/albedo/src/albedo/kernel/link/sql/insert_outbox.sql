-- albedo: binds seq:INTEGER
INSERT OR REPLACE INTO kernel_outbox(session, kernel, seq, frame)
SELECT @session, @kernel, @seq, @frame
WHERE EXISTS (
  SELECT 1 FROM kernel_records WHERE session = @session AND kernel = @kernel
);
