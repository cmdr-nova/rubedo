-- albedo: columns id:TEXT, name:TEXT, enabled:INTEGER
-- The imported hooks of the sessions go live with no usable key: both columns
-- take @unusable, a fresh reference to no key, whatever the import or a
-- resumed import from an older build wrote there. Name each hook, with its id,
-- for the move's report.
UPDATE webhook_hooks SET secret=@unusable,secret_ref=@unusable WHERE session IN (SELECT value FROM json_each(@sessions)) RETURNING id,name,enabled
