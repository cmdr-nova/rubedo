-- returns: ItemRow
SELECT id, session, text, done, created_at FROM checklist_items WHERE session=@session ORDER BY done, id DESC LIMIT @page
