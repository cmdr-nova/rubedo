UPDATE honcho_discord_jobs SET next_attempt=@due,failures=failures+1 WHERE id=@id
