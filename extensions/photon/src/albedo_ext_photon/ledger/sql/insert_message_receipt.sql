INSERT INTO photon_messages (session,server,recipient,guid) VALUES(@session,@server,@recipient,@guid) ON CONFLICT DO NOTHING RETURNING CAST(1 AS INTEGER) AS "present!"
