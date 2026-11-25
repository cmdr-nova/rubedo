UPDATE honcho_forks SET state='queued' WHERE session=@session AND state='requested'
