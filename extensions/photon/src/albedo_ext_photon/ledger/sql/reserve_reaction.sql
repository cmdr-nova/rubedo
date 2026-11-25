INSERT INTO photon_reactions(session,server,recipient,guid,attempted_at)
     SELECT session,server,recipient,guid,unixepoch() FROM photon_messages
      WHERE session=@session AND server=@server AND recipient=@recipient AND guid=@guid
        AND NOT EXISTS (
          SELECT CAST(1 AS INTEGER) AS "present!" FROM photon_reactions
           WHERE session=@session AND server=@server AND recipient=@recipient
             AND attempted_at > unixepoch() - 60
        )
     ON CONFLICT DO NOTHING RETURNING CAST(1 AS INTEGER) AS "present!"
