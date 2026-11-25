SELECT id AS id!, source FROM cells
WHERE session = @session AND status = 'saved' AND started = 1
ORDER BY rowid DESC
