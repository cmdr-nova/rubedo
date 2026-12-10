-- returns: SessionHookRow
SELECT name,event,matcher,source FROM session_hooks WHERE session=@session ORDER BY name LIMIT 64
