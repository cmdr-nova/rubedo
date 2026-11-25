-- returns: ItemRow
INSERT INTO checklist_items(session, text) VALUES(@session, @text) RETURNING id, session, text, done, created_at
