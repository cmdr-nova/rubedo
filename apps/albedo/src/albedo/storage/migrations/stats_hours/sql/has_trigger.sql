SELECT CAST(EXISTS(
  SELECT 1 FROM sqlite_master WHERE type = 'trigger' AND name = 'transcript_stats'
) AS INTEGER) AS installed!;
