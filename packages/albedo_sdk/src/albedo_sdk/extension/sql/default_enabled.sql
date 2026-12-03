SELECT CAST(EXISTS(
  SELECT 1 FROM extension_defaults WHERE name=@name
) AS INTEGER) AS enabled!
