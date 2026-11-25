SELECT id AS id!, payload AS payload!
FROM cells
WHERE (id = @id OR (id >= @nested_start AND id < @nested_end))
  AND payload IS NOT NULL
