-- albedo: binds cursor:INTEGER
UPDATE honcho_bindings SET grant_token=@token,cursor=@cursor,start_seq=@cursor,floor_seq=@cursor,backfill_cursor=-1,revision=revision+1,blocked='',failures=0,next_attempt=0 WHERE session=@session
