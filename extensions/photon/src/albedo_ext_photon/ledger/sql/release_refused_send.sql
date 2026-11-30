DELETE FROM photon_sends
WHERE session=@session AND server=@server AND recipient=@recipient AND send_key=@send_key AND sent_guid IS NULL
