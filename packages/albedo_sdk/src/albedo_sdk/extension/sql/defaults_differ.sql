SELECT CAST(
  EXISTS(SELECT value FROM json_each(@names) EXCEPT SELECT name FROM extension_defaults)
  OR EXISTS(SELECT name FROM extension_defaults EXCEPT SELECT value FROM json_each(@names))
AS INTEGER) AS differ!
