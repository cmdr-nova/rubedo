SELECT CAST(1 AS INTEGER) AS closed FROM session_family
WHERE session = @recipient AND closed_at IS NOT NULL AND EXISTS (
  SELECT 1 FROM mail WHERE recipient = @recipient AND payload IS NULL AND id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)))
);
