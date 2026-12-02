INSERT INTO discord_question_cards(set_id,bot,channel_id,message_id) VALUES(@set_id,@bot,@channel_id,@message_id)
ON CONFLICT(set_id) DO UPDATE SET bot=excluded.bot,channel_id=excluded.channel_id,message_id=excluded.message_id,draft='{}',open=1
