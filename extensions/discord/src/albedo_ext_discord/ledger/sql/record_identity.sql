UPDATE discord_bots SET user_id=@user_id,username=@username,application_id=COALESCE(@application_id,application_id) WHERE id=@id
