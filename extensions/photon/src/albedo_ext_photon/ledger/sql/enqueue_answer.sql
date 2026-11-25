INSERT INTO photon_outbox (session,server,recipient,guid,text)
         SELECT session,server,recipient,guid,@text FROM photon_messages
          WHERE session=@session AND server=@server AND recipient=@recipient AND guid=@guid
          AND NOT EXISTS (
           SELECT CAST(1 AS INTEGER) AS "present!" FROM photon_replies r
            WHERE r.session=@session AND r.server=@server AND r.recipient=@recipient AND r.guid=@guid
          )
         ON CONFLICT DO NOTHING
