SELECT
  CAST((SELECT MAX(delivered_at) FROM mail
    WHERE recipient = @child AND sender = @parent AND (
      kind IN ('task', 'request') OR (kind = 'message' AND EXISTS (
        SELECT 1 FROM session_family WHERE session = @child AND parent = @parent
      ))
    )) AS INTEGER) AS asked?,
  CAST((SELECT MAX(created_at) FROM mail WHERE recipient = @parent AND sender = @child) AS INTEGER) AS answered?;
