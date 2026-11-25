-- albedo: binds enabled:INTEGER
-- returns: HookRow
INSERT INTO webhook_hooks(id,session,name,secret,enabled,signature_header,signature_prefix) SELECT @id,@session,@name,@secret,@enabled,@header,@prefix WHERE (SELECT count(*) FROM webhook_hooks WHERE session=@session) < 32 RETURNING id AS id!,session,name,enabled,signature_header,signature_prefix,revision
