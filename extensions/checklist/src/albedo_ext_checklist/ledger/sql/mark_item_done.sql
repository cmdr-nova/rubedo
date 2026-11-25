-- returns: ItemRow
UPDATE checklist_items SET done=1, completion_order=CASE WHEN done=0 THEN (SELECT coalesce(max(completion_order), 0)+1 FROM checklist_items WHERE session=@session AND done=1) ELSE completion_order END WHERE session=@session AND id=@id RETURNING id, session, text, done, created_at
