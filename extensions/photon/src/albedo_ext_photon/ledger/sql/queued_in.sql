SELECT guid,text FROM photon_outbox
      WHERE session=@session AND server=@server AND recipient=@recipient ORDER BY rowid LIMIT 1
