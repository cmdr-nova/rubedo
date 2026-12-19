UPDATE checklist_items SET reminded=0 WHERE session=@session AND done=0 AND reminded=1
