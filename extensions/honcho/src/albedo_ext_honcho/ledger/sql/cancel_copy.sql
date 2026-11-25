DELETE FROM honcho_outbox WHERE session=@session AND copy_remote<>''
