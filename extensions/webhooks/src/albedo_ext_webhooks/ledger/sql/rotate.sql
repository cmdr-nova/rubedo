-- returns: HookRow
UPDATE webhook_hooks SET secret=@secret,revision=revision+1 WHERE id=@id AND session=@session AND revision=@revision RETURNING id AS id!,session AS session!,name,enabled,signature_header,signature_prefix,revision
