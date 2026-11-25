UPDATE honcho_bindings SET blocked=@reason,next_attempt=0 WHERE session=@session AND grant_token=@token
