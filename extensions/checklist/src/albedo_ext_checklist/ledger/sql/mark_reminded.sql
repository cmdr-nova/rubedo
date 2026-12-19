UPDATE checklist_items SET reminded=1 WHERE session=@session AND done=0 AND reminded=0
