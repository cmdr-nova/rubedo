SELECT key AS key!,hash,width,height,bytes FROM snapcompact_frames WHERE key IN (SELECT value FROM json_each(@keys))
