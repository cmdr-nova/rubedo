UPDATE OR IGNORE session_extensions
SET name = @new_name
WHERE name = @former
RETURNING session;
