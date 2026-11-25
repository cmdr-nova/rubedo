-- returns: HookRow
UPDATE webhook_hooks SET signature_header=@header,signature_prefix=@prefix,revision=revision+1 WHERE id=@id AND session=@session AND revision=@revision RETURNING id AS id!,session AS session!,name,enabled,signature_header,signature_prefix,revision
