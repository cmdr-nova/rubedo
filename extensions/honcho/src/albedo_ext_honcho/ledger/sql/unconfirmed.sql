UPDATE honcho_bindings SET blocked=@reason,next_attempt=@at WHERE session=@session AND grant_token=@token
