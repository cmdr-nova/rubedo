UPDATE honcho_bindings SET last_delivery=@now,next_attempt=0,failures=0,blocked='' WHERE session=@session AND grant_token=@token
