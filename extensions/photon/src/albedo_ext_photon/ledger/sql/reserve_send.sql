INSERT INTO photon_sends(session,server,recipient,send_key,client_id,kind,text)
VALUES(@session,@server,@recipient,@send_key,@client_id,@kind,@text)
ON CONFLICT DO NOTHING RETURNING CAST(1 AS INTEGER) AS present!
