SELECT session,name,secret,secret_ref,signature_header,signature_prefix,moved_to,moved_noted FROM webhook_hooks WHERE id=@id AND (enabled=1 OR moved_to IS NOT NULL)
