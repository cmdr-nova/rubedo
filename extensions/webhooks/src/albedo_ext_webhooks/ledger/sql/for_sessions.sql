-- returns: HookRow
SELECT id AS id!,session,name,enabled,signature_header,signature_prefix,revision FROM webhook_hooks WHERE moved_to IS NULL AND session IN (SELECT value FROM json_each(@sessions_json)) ORDER BY name
