INSERT OR IGNORE INTO extension_defaults(name)
SELECT value FROM json_each(@names)
