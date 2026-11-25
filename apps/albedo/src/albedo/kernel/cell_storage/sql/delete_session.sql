DELETE FROM cell_traces WHERE id IN (SELECT id FROM cells WHERE session=?)
