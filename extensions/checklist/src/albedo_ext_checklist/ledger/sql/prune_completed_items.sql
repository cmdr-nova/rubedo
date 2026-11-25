DELETE FROM checklist_items WHERE id IN (SELECT id FROM checklist_items WHERE session=@session AND done=1 ORDER BY completion_order DESC, id DESC LIMIT -1 OFFSET @max_done)
