-- albedo: binds guid:TEXT?
SELECT CAST(EXISTS(SELECT 1 FROM photon_replies WHERE session=@session AND server=@server AND recipient=@recipient AND guid=@guid AND sent_guid IS NOT NULL) AS INTEGER) AS sent!, CAST(EXISTS(SELECT 1 FROM photon_outbox WHERE session=@session AND server=@server AND recipient=@recipient) AS INTEGER) AS queued!
