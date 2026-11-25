-- albedo: binds delta:INTEGER, first:INTEGER
UPDATE kernel_records
SET out_seq = out_seq + @delta
WHERE kernel = @kernel AND out_seq >= @first;
