(length(@message)>length(last_seen) OR (length(@message)=length(last_seen) AND @message COLLATE BINARY>last_seen))
