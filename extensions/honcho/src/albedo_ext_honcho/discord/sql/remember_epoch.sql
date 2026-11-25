INSERT INTO honcho_owner_epochs(session,epoch) VALUES(@session,@epoch) ON CONFLICT(session) DO UPDATE SET epoch=excluded.epoch
