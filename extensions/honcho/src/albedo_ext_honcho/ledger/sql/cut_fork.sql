DELETE FROM honcho_fork_runs WHERE session=@session AND first_seq+delta>@keep
