SELECT CAST(name AS TEXT) AS name!
FROM sqlite_master
WHERE type = 'table'
  AND name IN ('persona_definitions', 'persona_file_baselines', 'persona_heads');
