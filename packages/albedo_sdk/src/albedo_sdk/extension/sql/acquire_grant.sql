INSERT OR IGNORE INTO session_extension_grants(session,name,token)
SELECT session,name,lower(hex(randomblob(16))) FROM session_extensions
WHERE session=@session AND name=@name AND enabled=1
