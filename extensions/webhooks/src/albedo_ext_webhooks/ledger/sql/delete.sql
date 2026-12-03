-- returns: DeletedHookRow
DELETE FROM webhook_hooks WHERE id=@id AND session=@session AND revision=@revision RETURNING id AS id!,session AS session!,name,enabled,signature_header,signature_prefix,revision,secret,secret_ref
