SELECT CAST(count(*) AS INTEGER) AS "total!" FROM checklist_items WHERE session=@session AND done=0 AND reminded=0
