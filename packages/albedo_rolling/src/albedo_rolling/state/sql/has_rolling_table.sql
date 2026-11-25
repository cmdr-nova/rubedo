SELECT CAST(EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='rolling_compaction_state') AS INTEGER) AS present!
