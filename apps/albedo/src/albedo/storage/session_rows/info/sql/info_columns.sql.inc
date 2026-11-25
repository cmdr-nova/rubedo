id AS id!, COALESCE(NULLIF(name, ''), NULLIF(title, ''), 'new session') AS title!,
cwd, COALESCE(provider, '') AS provider!, model, protocol, stage,
last_assistant_at, effort, fast, cyber_access,
