UPDATE honcho_bindings SET backfill_cursor=floor_seq WHERE session=@session AND backfill_cursor=-1
