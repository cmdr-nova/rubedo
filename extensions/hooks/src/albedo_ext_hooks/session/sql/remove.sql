DELETE FROM session_hooks WHERE session=@session AND name=@name RETURNING name
