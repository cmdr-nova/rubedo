UPDATE discord_bots SET enabled=0,revision=revision+1 WHERE session=@session AND enabled=1 RETURNING name
