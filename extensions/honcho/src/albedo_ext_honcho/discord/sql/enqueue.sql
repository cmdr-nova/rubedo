-- albedo: binds recall:INTEGER, due:INTEGER
INSERT INTO honcho_discord_jobs(session,bot,epoch,channel,author,message,grant_token,target,content,recall,created,next_attempt)
VALUES(@session,@bot,@epoch,@channel,@author,@message,@token,@target,@content,@recall,@created,@due)
ON CONFLICT(bot,channel,message) DO NOTHING
