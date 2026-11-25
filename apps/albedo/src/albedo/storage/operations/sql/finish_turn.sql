UPDATE input_turns SET state=@state,ended_at=@ended_at
WHERE id=@id AND state='running';
