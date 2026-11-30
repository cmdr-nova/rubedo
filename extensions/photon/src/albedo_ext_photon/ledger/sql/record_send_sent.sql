UPDATE photon_sends SET sent_guid=@sent
WHERE session=@session AND server=@server AND recipient=@recipient AND send_key=@send_key
