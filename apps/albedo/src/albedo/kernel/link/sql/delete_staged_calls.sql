DELETE FROM kernel_calls WHERE kernel IN (SELECT kernel FROM kernel_stages WHERE session=@session)
