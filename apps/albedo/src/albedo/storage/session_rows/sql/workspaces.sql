SELECT cwd AS location!, CAST(COUNT(*) AS INTEGER) AS use_count!,
  CAST(MAX(last_assistant_at) AS INTEGER) AS activity_at?
FROM sessions WHERE stage != @importing
GROUP BY cwd ORDER BY cwd;
