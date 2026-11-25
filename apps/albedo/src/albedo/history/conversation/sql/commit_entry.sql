INSERT INTO transcript(session,payload,timestamp,provider,thought_ms,row_class,turn_id,progress_call_id,tool_title,tool_failed,phase,produced_by,row_kind,stamped)
VALUES(@session,@payload,@timestamp,@provider,@thought_ms,@row_class,@turn_id,@progress_call_id,@tool_title,@tool_failed,@phase,@produced_by,@row_kind,1)
RETURNING seq;
