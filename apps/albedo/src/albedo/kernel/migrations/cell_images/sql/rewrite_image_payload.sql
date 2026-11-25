-- albedo: binds row_id:INTEGER
UPDATE cells SET payload = @payload WHERE rowid = (@row_id + 0);
