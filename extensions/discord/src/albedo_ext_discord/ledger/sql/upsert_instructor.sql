INSERT INTO discord_instructors(bot,user_id,name,added_at) VALUES(@bot,@user_id,@name,@added_at) ON CONFLICT(bot,user_id) DO UPDATE SET name=COALESCE(excluded.name,name)
