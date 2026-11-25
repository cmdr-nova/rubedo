DELETE FROM photon_pending_reads WHERE session=@session AND server=@server AND recipient=@recipient AND letter_id=@id RETURNING CAST(1 AS INTEGER) AS "present!"
