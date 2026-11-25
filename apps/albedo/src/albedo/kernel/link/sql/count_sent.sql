-- albedo: binds seq:INTEGER
UPDATE kernel_records
SET out_seq = max(out_seq, @seq)
WHERE kernel = @kernel;
