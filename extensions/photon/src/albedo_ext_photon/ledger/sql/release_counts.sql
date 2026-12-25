-- albedo: columns outbox_rows:INTEGER,pending_reads:INTEGER,unconfirmed_replies:INTEGER,unconfirmed_sends:INTEGER
SELECT (SELECT COUNT(*) FROM photon_outbox) AS outbox_rows,
       (SELECT COUNT(*) FROM photon_pending_reads) AS pending_reads,
       (SELECT COUNT(*) FROM photon_replies WHERE sent_guid IS NULL) AS unconfirmed_replies,
       (SELECT COUNT(*) FROM photon_sends WHERE sent_guid IS NULL) AS unconfirmed_sends
