DELETE FROM extension_defaults
WHERE name NOT IN (SELECT value FROM json_each(@names))
