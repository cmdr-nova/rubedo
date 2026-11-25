DELETE FROM kernel_calls WHERE kernel IN (SELECT kernel FROM kernel_links WHERE session=@session)
