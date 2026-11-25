UPDATE webhook_hooks SET moved_to=coalesce(moved_to,''),moved_noted=1 WHERE id=@id
