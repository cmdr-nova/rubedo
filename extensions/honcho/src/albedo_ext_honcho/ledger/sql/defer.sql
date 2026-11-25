UPDATE honcho_bindings SET next_attempt=@at,failures=failures+1 WHERE session=@session AND grant_token=@token
