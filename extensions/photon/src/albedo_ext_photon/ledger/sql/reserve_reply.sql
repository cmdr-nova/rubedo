INSERT INTO photon_replies(session,server,recipient,guid,text)
SELECT session,server,recipient,guid,@text FROM photon_messages
WHERE session=@session AND server=@server AND recipient=@recipient AND guid=@guid
ON CONFLICT DO NOTHING RETURNING CAST(1 AS INTEGER) AS present!
