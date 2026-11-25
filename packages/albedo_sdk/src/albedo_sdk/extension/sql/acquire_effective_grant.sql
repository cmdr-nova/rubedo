-- albedo: binds enabled:INTEGER
INSERT INTO session_effective_extension_grants(session,name,token,default_enabled)
SELECT @session,@name,COALESCE(
  (SELECT token FROM session_extension_grants WHERE session=@session AND name=@name),lower(hex(randomblob(16)))
),@enabled
WHERE COALESCE((SELECT enabled FROM session_extensions WHERE session=@session AND name=@name),@enabled)=1
ON CONFLICT(session,name) DO UPDATE SET default_enabled=excluded.default_enabled
WHERE default_enabled<>excluded.default_enabled
