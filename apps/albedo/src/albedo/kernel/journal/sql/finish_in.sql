UPDATE cells SET status='finished',payload=? WHERE id=? AND status='saved' RETURNING id AS id!
