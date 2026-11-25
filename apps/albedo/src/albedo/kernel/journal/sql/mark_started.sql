-- albedo: binds call:TEXT?, id:TEXT
UPDATE cells SET started = 1, start_call = @call
WHERE id = @id AND status = 'saved'
  AND (started = 0 OR start_call = @call)
RETURNING id AS id!
