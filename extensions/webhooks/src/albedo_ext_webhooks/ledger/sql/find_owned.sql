-- returns: HookRow
SELECT id AS id!,session,name,enabled,signature_header,signature_prefix,revision FROM webhook_hooks WHERE id=@id AND session=@session
