SELECT CAST(NOT EXISTS(
  SELECT 1
  FROM session_extensions
  WHERE session=@session AND name=@name AND enabled=0
) AS INTEGER) AS allowed!
