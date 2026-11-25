SELECT EXISTS(SELECT 1 FROM honcho_outbox WHERE session=@session AND seq<=@cutoff) AS pending
