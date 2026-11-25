-- returns: ItemRow
SELECT id, session, text, done, created_at FROM checklist_items WHERE session=@session AND done=0 ORDER BY id
