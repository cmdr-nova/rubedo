SELECT CAST(EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='snapcompact_archive') AS INTEGER) AS present!
