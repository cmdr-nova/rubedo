-- Publishes a new pairing, or no pairing, under the next generation.
INSERT INTO photon_pairing(id,generation,session,server,recipient) VALUES(1,1,@session,@server,@recipient)
ON CONFLICT(id) DO UPDATE SET generation=generation+1,session=excluded.session,server=excluded.server,recipient=excluded.recipient
RETURNING generation
