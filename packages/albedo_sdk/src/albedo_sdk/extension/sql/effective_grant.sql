-- albedo: binds enabled:INTEGER
SELECT token FROM session_effective_extension_grants g
WHERE session=@session AND name=@name AND COALESCE(
  (SELECT c.enabled FROM session_extensions c WHERE c.session=g.session AND c.name=g.name),@enabled
)=1
UNION ALL
SELECT token FROM session_extension_grants WHERE session=@session AND name=@name
AND NOT EXISTS (SELECT 1 FROM session_effective_extension_grants WHERE session=@session AND name=@name)
