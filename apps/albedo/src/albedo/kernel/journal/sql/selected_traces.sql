SELECT id AS id!, payload FROM cell_traces WHERE id IN (SELECT CAST(value AS TEXT) FROM json_each(@ids));
