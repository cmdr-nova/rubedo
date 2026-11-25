-- albedo: binds keep:INTEGER
UPDATE honcho_fork_runs SET last_seq=@keep-delta WHERE session=@session AND last_seq+delta>@keep
