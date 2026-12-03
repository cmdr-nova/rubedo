SELECT CAST(EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='compaction_notes') AS INTEGER) AS present!
