-- albedo: binds enabled:INTEGER
SELECT EXISTS(SELECT 1 FROM session_effective_extension_grants
WHERE name=@name AND default_enabled=1-@enabled) AS changed
