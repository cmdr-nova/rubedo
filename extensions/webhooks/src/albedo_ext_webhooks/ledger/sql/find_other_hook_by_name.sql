-- returns: HookRow
SELECT id AS id!,session AS session!,name,enabled,signature_header,signature_prefix,revision FROM webhook_hooks WHERE session=@session AND name=@name AND id<>@id
