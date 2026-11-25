INSERT INTO honcho_forks(session,parent,parent_remote,parent_grant,parent_revision,cutoff)
SELECT @session,session,remote,grant_token,revision,@cutoff FROM honcho_bindings WHERE session=@parent
