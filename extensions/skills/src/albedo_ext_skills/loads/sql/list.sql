SELECT name,scope,source,count,first_at,last_at FROM skill_loads WHERE session=@session ORDER BY first_at,name LIMIT 256
