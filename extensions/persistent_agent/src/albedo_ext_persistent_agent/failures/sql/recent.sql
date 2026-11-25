SELECT nodes FROM persistent_agent_failed_merge WHERE session=@session AND failed_ms>=@cutoff_ms
