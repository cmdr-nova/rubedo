-- returns: HookRow
UPDATE webhook_hooks SET name=@name,enabled=@enabled,signature_header=@signature_header,signature_prefix=@prefix,revision=revision+1 WHERE id=@id AND session=@session AND revision=@revision RETURNING id AS id!,session,name,enabled,signature_header,signature_prefix,revision
