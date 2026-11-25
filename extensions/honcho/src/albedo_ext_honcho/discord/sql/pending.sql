SELECT j.id,j.session,j.bot,j.epoch,j.channel,j.author,j.message,j.grant_token,j.target,j.content,j.recall,j.created,j.attempted,j.next_attempt,j.failures
FROM honcho_discord_jobs j
WHERE j.session=@session ORDER BY j.next_attempt,j.id LIMIT 1
