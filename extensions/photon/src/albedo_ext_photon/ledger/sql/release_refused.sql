DELETE FROM photon_replies WHERE session=@session AND server=@server AND recipient=@recipient AND guid=@guid AND sent_guid IS NULL
