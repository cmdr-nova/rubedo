INSERT INTO webhook_permissions(session,agent_manage,revision) VALUES(@session,@enabled,1) ON CONFLICT(session) DO UPDATE SET agent_manage=excluded.agent_manage,revision=revision+1
