DELETE FROM honcho_outbox WHERE session=@session AND seq>@keep
