-- albedo: binds id:TEXT?, now:INTEGER
INSERT INTO artifacts(id,key,session,workspace,title,version,created_at,updated_at) VALUES(@id,@key,@session,@workspace,@title,1,@now,@now)
