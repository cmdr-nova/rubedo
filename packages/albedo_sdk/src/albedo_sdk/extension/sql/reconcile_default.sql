-- albedo: binds enabled:INTEGER
UPDATE session_effective_extension_grants SET default_enabled=@enabled
WHERE name=@name AND default_enabled<>@enabled
