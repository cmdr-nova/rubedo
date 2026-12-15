INSERT INTO photon_replies(session,server,recipient,guid,kind,text)
SELECT session,server,recipient,guid,@kind,@text FROM photon_messages
WHERE session=@session AND server=@server AND recipient=@recipient AND guid=@guid
ON CONFLICT DO NOTHING RETURNING CAST(1 AS INTEGER) AS present!
