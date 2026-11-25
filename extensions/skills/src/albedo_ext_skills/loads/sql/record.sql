-- albedo: binds now:INTEGER
INSERT INTO skill_loads(session,name,scope,source,first_at,last_at) VALUES(@session,@name,@scope,@source,@now,@now) ON CONFLICT(session,name) DO UPDATE SET count=count+1,scope=excluded.scope,source=excluded.source,last_at=excluded.last_at
