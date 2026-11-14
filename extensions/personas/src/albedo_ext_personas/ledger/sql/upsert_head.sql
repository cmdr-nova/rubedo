INSERT INTO persona_heads(workspace,id,revision,archived) VALUES(:workspace,:id,:revision,0)
ON CONFLICT(workspace,id) DO UPDATE SET revision=excluded.revision,archived=0;
