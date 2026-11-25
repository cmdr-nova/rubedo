SELECT t.payload,c.session FROM cell_traces t JOIN cells c ON c.id=t.id WHERE t.id=?
