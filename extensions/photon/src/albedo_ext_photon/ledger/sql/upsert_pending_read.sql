INSERT INTO photon_pending_reads(session,server,recipient,letter_id) VALUES(@session,@server,@recipient,@key)
         ON CONFLICT(session,server,recipient) DO UPDATE SET letter_id=excluded.letter_id
