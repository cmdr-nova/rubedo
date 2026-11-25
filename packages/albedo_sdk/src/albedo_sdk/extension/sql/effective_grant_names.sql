-- Selection reads this at turn admission. Step between extension names in the
-- covering index so a long-lived daemon does not scan every session's grant.
WITH RECURSIVE names(name) AS (
  SELECT MIN(name) FROM session_effective_extension_grants
  UNION ALL
  SELECT (SELECT MIN(g.name) FROM session_effective_extension_grants g WHERE g.name>names.name)
  FROM names WHERE name IS NOT NULL
)
SELECT COALESCE(name,'') AS name FROM names WHERE name IS NOT NULL
