-- albedo: binds cursor:INTEGER, floor_seq:INTEGER
INSERT INTO honcho_bindings(session,grant_token,endpoint,workspace,human,assistant,remote,cursor,start_seq,floor_seq) VALUES(@session,@token,@endpoint,@workspace,@human,@assistant,@remote,@cursor,@cursor,@floor_seq)
