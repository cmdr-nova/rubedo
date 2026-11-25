UPDATE webhook_hooks SET moved_to=coalesce(moved_to,''),moved_noted=1 WHERE moved_noted=0 AND id=(SELECT hook FROM webhook_deliveries WHERE id=@delivery) RETURNING name
